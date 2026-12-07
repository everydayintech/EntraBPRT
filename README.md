# EntraBPRT

<p>
  <a href="https://0rwx.com">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="https://0rwx.com/static/AI-W-dark.svg">
      <source media="(prefers-color-scheme: light)" srcset="https://0rwx.com/static/AI-W-light.svg">
      <img alt="0rwx AI:W" src="https://0rwx.com/static/AI-W-light.svg" height="28">
    </picture>
  </a>
</p>

**Zero-dependency PowerShell module for creating Microsoft Entra ID Bulk Enrollment Tokens (BPRT) and automating their rotation into Azure Key Vault from an Azure Automation Account using Managed Identity.**

- **Pure `Invoke-RestMethod`** — no `Az.*`, `Microsoft.Graph`, MSAL, or AADInternals dependencies; works on PowerShell 5.1 and PowerShell 7+.
- **Empirically verified against live Entra ID** — enforces the real **90-day UTC** lifetime ceiling (preventing `AADSTS901142` and midnight timezone bugs), warns on FIDO2/Passkey/TAP tokens (`AADSTS135010`), preserves session cookie affinity (`-WebSession`), and uses fresh `PackageId` GUIDs on retry (preventing `AADSTS90202`).
- **Turnkey Azure Automation + Key Vault rotation** — Managed Identity authenticates directly to Key Vault (REST `api-version=7.4`), skips rotation while `> RenewBeforeDays` remain, and never prints raw BPRTs to logs.
- **Ready-to-deploy IaC** — includes Bicep ([deploy/main.bicep](deploy/main.bicep)) and self-contained ARM JSON ([deploy/azuredeploy.json](deploy/azuredeploy.json)) supporting both **creating a new Key Vault** and **reusing an existing Key Vault**.

---

## Installation

Once published to the PowerShell Gallery:

```powershell
Install-Module -Name EntraBPRT -Scope CurrentUser
```

Or import directly from this repository:

```powershell
Import-Module ./EntraBPRT/EntraBPRT.psd1 -Force
```

---

## Quick Start

### 1. Create a 90-Day BPRT (Pipeline API)

```powershell
$cred = Get-Credential # Dedicated cloud-only service account (password-only, amr=[pwd])

$bprt = Get-EntraDrsToken -Tenant 'contoso.onmicrosoft.com' -Credential $cred |
        New-EntraBulkToken -Name 'BPRT-Prod'

$bprt | Select-Object Username, PackageId, ExpiresUtc
```

Optionally write `<upn>-BPRT.json` to disk:

```powershell
Get-EntraDrsToken -Tenant $tenantId -Credential $cred |
    New-EntraBulkToken -Name 'Autopilot-Prod' -OutputPath './tokens'
```

Interactive testing (sign in with password + non-FIDO MFA; avoid FIDO2/Passkey/TAP):

```powershell
Get-EntraDrsToken -Tenant $tenantId -UseDeviceCode |
    New-EntraBulkToken -Name 'Autopilot-Test'
```

### 2. Automated Rotation in Azure Automation (Managed Identity + Key Vault)

Inside an Azure Automation PowerShell 7.2 runbook (see [deploy/runbooks/Sync-EntraBPRT.ps1](deploy/runbooks/Sync-EntraBPRT.ps1)):

```powershell
Import-Module EntraBPRT

Sync-EntraBulkTokenToKeyVault `
    -TenantId '00000000-0000-0000-0000-000000000000' `
    -VaultName 'kv-entrabprt-prod01'
```

Deploy the Automation Account, Managed Identity RBAC (`Key Vault Secrets Officer`), module, runbook, and weekly schedule:

```bash
# Create a new Key Vault (default: useExistingKeyVault=false)
az deployment group create \
  --resource-group rg-entrabprt-prod \
  --template-file deploy/main.bicep \
  --parameters automationAccountName=aa-entrabprt-prod keyVaultName=kv-entrabprt-prod01 tenantId=<tenant-guid>

# Or reuse an existing Key Vault (same or different resource group)
az deployment group create \
  --resource-group rg-entrabprt-prod \
  --template-file deploy/main.bicep \
  --parameters automationAccountName=aa-entrabprt-prod useExistingKeyVault=true keyVaultName=<existing-kv> existingKeyVaultResourceGroup=<existing-kv-rg> tenantId=<tenant-guid>
```

Full walkthrough (including Azure Portal ARM deployment and Key Vault credential seeding): **[docs/automation-setup.md](docs/automation-setup.md)**.

---

## Exported Cmdlets

| Cmdlet | Purpose |
| --- | --- |
| `Get-EntraDrsToken` | Acquires a DRS access token (`urn:ms-drs:enterpriseregistration.windows.net`) via ROPC (`-Credential`) or Device Code (`-UseDeviceCode`). |
| `New-EntraBulkToken` | Mints a Bulk Enrollment Token via `/webapp/bulkaadjtoken/begin` + `/poll` with JWT pre-flight checks, 90-day UTC cap, cookie affinity, and smart retry. |
| `Get-EntraKeyVaultSecret` | Reads a Key Vault secret over REST (`api-version=7.4`) using Managed Identity or a bearer token. |
| `Set-EntraKeyVaultSecret` | Writes a Key Vault secret with `attributes.exp`, `contentType`, and tags using Managed Identity or a bearer token. |
| `Sync-EntraBulkTokenToKeyVault` | Turnkey Automation Account cmdlet: skips if valid `> RenewBeforeDays`, otherwise reads service account credentials from Key Vault, mints a fresh BPRT, and writes it back. |

---

## Documentation & Built-In Module Help

All session findings and Entra ID prerequisites are documented **both inside the module** and in `docs/`:

```powershell
Get-Help about_EntraBPRT
Get-Help New-EntraBulkToken -Full
Get-Help Sync-EntraBulkTokenToKeyVault -Full
```

- **[docs/findings-and-prerequisites.md](docs/findings-and-prerequisites.md)** — Verified 90-day UTC ceiling, FIDO2/Passkey `AADSTS135010` root cause, Managed Identity architecture, tenant prerequisites (`AADJ CSP`, `SyncFabric`, `deviceRegistrationPolicy`), and error-code guide.
- **[docs/automation-setup.md](docs/automation-setup.md)** — Complete Azure Automation + Key Vault setup guide (new vs. existing Key Vault, Bicep & ARM Portal deployment).

---

## Testing, Packaging & Publishing to PowerShell Gallery

Run the zero-dependency validation and unit test suite:

```powershell
pwsh -NoProfile -File ./tests/EntraBPRT.Tests.ps1
```

Package locally (runs manifest validation, unit tests, and outputs `dist/nupkg/EntraBPRT.<version>.nupkg` + Azure Automation `dist/EntraBPRT-<version>.zip`):

```powershell
./scripts/Publish-EntraBPRT.ps1 -PackageOnly
```

Dry-run and publish to the PowerShell Gallery (`Publish-PSResource` on PowerShell 7 with automatic `Publish-Module` fallback):

```powershell
$env:PSGALLERY_API_KEY = '<your-psgallery-api-key>'
./scripts/Publish-EntraBPRT.ps1 -WhatIf
./scripts/Publish-EntraBPRT.ps1
```

---

## AI Disclosure (`0rwx.com` `AI:W`)

This project is labeled **[AI:W](https://0rwx.com)** under the [0rwx.com](https://0rwx.com) standard: AI collaborated in writing code, deployment templates, and documentation under human direction, review, and live verification.

## Authors & License

- **Authors:** J. Ammann & A. Tuor
- **License:** [GNU Affero General Public License v3.0 or later (AGPL-3.0-or-later)](LICENSE) — a strong copyleft license ensuring improvements to this module and its network/automation deployments are shared back with the community.
