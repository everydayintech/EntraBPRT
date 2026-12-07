# Entra ID Bulk Enrollment Token (BPRT) — Findings & Prerequisites

This document summarizes all empirically verified Microsoft Entra ID behaviors and tenant prerequisites discovered during live testing and baked into **EntraBPRT** (also available offline inside the module via `Get-Help about_EntraBPRT`).

---

## Verified Entra ID Findings

### 1. Maximum BPRT Lifetime is 90 Days from UTC Date (Not 180 Days)

Older Microsoft documentation, Windows Configuration Designer (WCD) guides, and legacy scripts claim bulk tokens can be valid for up to 180 days. Live binary search against `POST /webapp/bulkaadjtoken/begin` confirmed:

- **`UTC date + 90 days`**: Succeeds.
- **`UTC date + 91..365 days`**: Fails with `AADSTS901142: Bad request - requested token lifetime exceeds allowed limit`.

**Timezone trap:** In UTC+ timezones (for example CET/CEST), computing `(Get-Date).AddDays(90)` between `00:00` and `00:59` local time resolves to `UTC + 91 days` and triggers `AADSTS901142`. `New-EntraBulkToken` always computes expiration from `[DateTime]::UtcNow.Date.AddDays(90)` and caps higher values with a warning (or throws with `-StrictExpiry`).

### 2. FIDO2 / Passkey / Passwordless / TAP Sign-In Fails with `AADSTS135010`

When the DRS access token contains `fido`, `ngcmfa`, or `tap` in the JWT `amr` claim — even alongside `pwd` and `mfa` (e.g., `amr=[pwd,fido,mfa]`) — `/webapp/bulkaadjtoken/poll` fails with:

```text
AADSTS240004: Authorization code not received from authorize endpoint call.
Error: AADSTS135010: UserPrincipal doesn't have the key ID configured.
```

This occurs across both Azure AD PowerShell (`1b730954-1685-4b74-9bfd-dac224a7b894`) and WCD (`de0853a1-ab20-47bd-990b-71ad5077ac7b`) client IDs. Authenticating with a cloud-native password-only account via ROPC (`amr=[pwd]`) succeeds immediately on the first poll. `New-EntraBulkToken` inspects the caller JWT before calling `/begin` and warns immediately if `fido`, `ngcmfa`, or `tap` is present.

### 3. Why Managed Identity + Dedicated Cloud Service Account is Required

Entra ID's `/webapp/bulkaadjtoken` endpoints require a **user sign-in context** (`upn` claim + eligible directory role). App-only Managed Identity tokens lack `upn` and cannot mint a BPRT directly.

The clean, secret-free Azure Automation pattern is:

```mermaid
flowchart LR
    AA["Azure Automation Account\n(System-Assigned Managed Identity)"]
    KV["Azure Key Vault\n(RBAC: Key Vault Secrets Officer)"]
    DRS["Entra ID DRS\n(/oauth2/token + /webapp/bulkaadjtoken)"]

    AA -- "1. MI Auth: Read entra-bprt expiry\n& entra-bprt-service-account" --> KV
    AA -- "2. ROPC (amr=[pwd]) + /begin & /poll" --> DRS
    DRS -- "3. 90-day BPRT" --> AA
    AA -- "4. MI Auth: Store entra-bprt\n(exp + metadata tags)" --> KV
```

No Azure credentials or client secrets are stored in runbooks or Automation variables, and zero `Az.*` modules are required.

### 4. Backend Behavior, Session Affinity, and Retry Rules

- **`GET /poll` creates the Entra user (not `POST /begin`):** The backend creates `package_<PackageId>@<domain>` (`Add user` + `Update PasswordProfile` by `Azure ESTS Service`) during `/poll`.
- **Affinity cookies:** `POST /begin` sets gateway cookies (`esctx`, `fpc`, `x-ms-gateway-slice`, `stsservicecookie`). `New-EntraBulkToken` preserves them via `-WebSession` and URL-encodes `flowToken`.
- **Never reuse a `PackageId` or re-poll a finalized error:** Re-polling a `CompleteError` `flowToken` or calling `/begin` again with an already-created `PackageId` returns `AADSTS90202` (`server_error`). `New-EntraBulkToken` uses a fresh GUID on retry unless `-PackageId` was explicitly pinned.

---

## Entra ID Tenant Prerequisites

### 1. Required First-Party Service Principals

Ensure both Microsoft first-party service principals exist and are enabled:

| Service Principal | AppId |
| --- | --- |
| **AADJ CSP** | `b90d5b8f-5503-4153-b545-b31cecfaece2` |
| **Microsoft.Azure.SyncFabric** | `00000014-0000-0000-c000-000000000000` |

Create if missing (Microsoft Graph PowerShell):

```powershell
Connect-MgGraph -Scopes 'Application.ReadWrite.All'

foreach ($appId in @(
    'b90d5b8f-5503-4153-b545-b31cecfaece2', # AADJ CSP
    '00000014-0000-0000-c000-000000000000'  # Microsoft.Azure.SyncFabric
)) {
    if (-not (Get-MgServicePrincipal -Filter "appId eq '$appId'")) {
        New-MgServicePrincipal -AppId $appId
    }
}
```

### 2. Device Registration Policy — Allowed to Join

In **Entra admin center → Devices → Device settings → Users may join devices to Microsoft Entra**:

- Set to **All**, **or**
- Set to **Selected** and include **both**:
  1. The dedicated BPRT service account (or its group), **and**
  2. A **dynamic security group** matching Entra's bulk enrollment accounts:
     ```text
     (user.userPrincipalName -startsWith "package_")
     ```

### 3. Device Registration Policy — Require MFA to Register or Join Devices

For unattended ROPC authentication (`Get-EntraDrsToken -Credential`), the tenant-wide legacy toggle **Require Multifactor Authentication to register or join devices with Microsoft Entra** (`deviceRegistrationPolicy.multiFactorAuthConfiguration`) must be **`notRequired`** (**No**).

> [!IMPORTANT]
> That legacy toggle has **no per-user exclusions** and forces DRS (`01cb2876-7ebd-4aa4-9cc9-d28bd4d359a9`) to reject ROPC with `AADSTS50079`. Instead, enforce MFA for all human users with a **Conditional Access** policy targeting the **Register or join devices** user action, excluding only the BPRT service account and the dynamic `package_*` group.

### 4. Dedicated Cloud-Only BPRT Service Account

- Cloud-native Entra user (e.g., `svc-bprt@contoso.onmicrosoft.com`), long random password, password never expires (or rotated on a schedule alongside the Key Vault secret).
- Assign a least-privilege directory role: **Cloud Device Administrator** or **Intune Administrator** (Global Administrator and Windows 365 Administrator also work, but prefer least privilege).
- Exclude the service account from Conditional Access MFA policies for the DRS resource (`01cb2876-7ebd-4aa4-9cc9-d28bd4d359a9`) / legacy auth blocks, and optionally restrict sign-in to trusted Azure egress or monitor sign-in logs.

---

## Error Code Reference

| Error Code | Root Cause | Resolution |
| --- | --- | --- |
| `AADSTS901142` | Requested expiry exceeds Entra's 90-day UTC limit | Use default (`UTC+90d`) or pass a date `<= [DateTime]::UtcNow.Date.AddDays(90)` |
| `AADSTS240004` / `AADSTS135010` | Caller token contains `fido` / `ngcmfa` / `tap` in `amr` | Authenticate with password-only cloud service account (`Get-EntraDrsToken -Credential`) |
| `AADSTS90202` | Reused `PackageId` or re-polled finalized error `flowToken` | Let `New-EntraBulkToken` generate a fresh GUID per attempt |
| `AADSTS650051` | Missing first-party service principal (`AADJ CSP` / `SyncFabric`) | Provision the missing service principal (see Prerequisites #1) |
| `AADSTS50079` | MFA enforced on DRS during ROPC | Set `multiFactorAuthConfiguration = "notRequired"` and use CA with service-account exclusion |
| `AADSTS90092` | Missing eligible role or blocked from Entra join | Assign Cloud Device Admin / Intune Admin and add user + `package_*` group to `allowedToJoin` |
