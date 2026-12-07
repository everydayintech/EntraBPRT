# Azure Automation & Key Vault Setup Guide

This guide deploys an **Azure Automation Account** with a **System-Assigned Managed Identity** that automatically refreshes your Microsoft Entra ID Bulk Enrollment Token (BPRT) and stores it in **Azure Key Vault** — with **zero `Az.*` modules** and **zero Azure credentials stored in runbooks**.

Because Entra ID caps BPRTs at **90 days**, the default schedule runs **weekly** with `RenewBeforeDays = 14`:
- Runs when `> 14` days remain: **Skipped** (zero extra `package_<guid>` users created).
- Runs when `<= 14` days remain (around day 76) or secret is missing: **Rotated** automatically.

---

## Step 1: Complete Entra ID Prerequisites

Before deploying Azure resources, ensure the prerequisites in [findings-and-prerequisites.md](findings-and-prerequisites.md) are in place:

1. `AADJ CSP` (`b90d5b8f-5503-4153-b545-b31cecfaece2`) and `Microsoft.Azure.SyncFabric` (`00000014-0000-0000-c000-000000000000`) service principals exist.
2. Dedicated cloud-only BPRT service account created (e.g., `svc-bprt@contoso.onmicrosoft.com`) with **Cloud Device Administrator** or **Intune Administrator** role.
3. Device join allowed for both the service account and a dynamic group `(user.userPrincipalName -startsWith "package_")`.
4. Legacy device-join MFA toggle set to **No** (`notRequired`), with human MFA enforced via Conditional Access (excluding the BPRT service account and `package_*` group).

---

## Step 2: Deploy the Automation Account & Key Vault

Choose **Option A (Create a new Key Vault)** or **Option B (Use an existing Key Vault)** using either Bicep (Azure CLI) or the self-contained ARM template (`deploy/azuredeploy.json`) in the Azure Portal.

> [!NOTE]
> Both templates assign the built-in **Key Vault Secrets Officer** (`b86a8fe4-44ce-4948-aee5-eccb2c155cd7`) RBAC role to the Automation Account's Managed Identity. If reusing an existing Key Vault, ensure **Azure role-based access control (RBAC)** is enabled on that vault (or grant equivalent Get/Set secret access policy permissions).

### Option A — Create a New Key Vault (Bicep / Azure CLI)

```bash
RG="rg-entrabprt-prod"
LOCATION="westeurope"
TENANT_ID="<your-entra-tenant-guid>"

az group create --name "$RG" --location "$LOCATION"

az deployment group create \
  --resource-group "$RG" \
  --template-file deploy/main.bicep \
  --parameters \
    automationAccountName="aa-entrabprt-prod" \
    useExistingKeyVault=false \
    keyVaultName="kv-entrabprt-prod01" \
    tenantId="$TENANT_ID"
```

### Option B — Use an Existing Key Vault (Bicep / Azure CLI)

Works whether the existing Key Vault is in the **same** resource group or a **different** resource group:

```bash
RG="rg-entrabprt-prod"
EXISTING_KV_RG="rg-shared-security"
EXISTING_KV_NAME="kv-shared-prod01"
TENANT_ID="<your-entra-tenant-guid>"

az deployment group create \
  --resource-group "$RG" \
  --template-file deploy/main.bicep \
  --parameters \
    automationAccountName="aa-entrabprt-prod" \
    useExistingKeyVault=true \
    keyVaultName="$EXISTING_KV_NAME" \
    existingKeyVaultResourceGroup="$EXISTING_KV_RG" \
    tenantId="$TENANT_ID"
```

### Option C — Deploy via Azure Portal (ARM JSON)

1. In the Azure Portal, open **Deploy a custom template** → **Build your own template in the editor**.
2. Paste or upload [deploy/azuredeploy.json](../deploy/azuredeploy.json) and click **Save**.
3. Fill in the parameters (toggle `useExistingKeyVault` to `true` or `false`; set `existingKeyVaultResourceGroup` if reusing a vault in another resource group) and deploy.

> [!TIP]
> **Testing before PowerShell Gallery publication?** Pass `installModuleFromGallery=false` during deployment, zip the `EntraBPRT/` directory (`Compress-Archive -Path ./EntraBPRT -DestinationPath EntraBPRT.zip`), and upload it under **Automation Account → Modules → Add a module (PowerShell 7.2)**.

---

## Step 3: Upload & Publish the Runbook (If `runbookContentUri` Was Omitted)

If you did not pass a public HTTPS `runbookContentUri` parameter at deployment time, upload [deploy/runbooks/Sync-EntraBPRT.ps1](../deploy/runbooks/Sync-EntraBPRT.ps1), publish it, and link the weekly schedule:

```bash
RG="rg-entrabprt-prod"
AA="aa-entrabprt-prod"
KV="kv-entrabprt-prod01"
TENANT_ID="<your-entra-tenant-guid>"

az automation runbook replace-content \
  --resource-group "$RG" \
  --automation-account-name "$AA" \
  --name Sync-EntraBPRT \
  --content @deploy/runbooks/Sync-EntraBPRT.ps1

az automation runbook publish \
  --resource-group "$RG" \
  --automation-account-name "$AA" \
  --name Sync-EntraBPRT
```

Then in the Azure Portal (**Automation Account → Runbooks → Sync-EntraBPRT → Link to schedule**), link `Weekly-EntraBPRT-Sync` with:

| Parameter | Example Value |
| --- | --- |
| `TenantId` | `<your-entra-tenant-guid>` |
| `VaultName` | `kv-entrabprt-prod01` |
| `SecretName` | `entra-bprt` |
| `CredentialSecretName` | `entra-bprt-service-account` |
| `PackageName` | `EntraBPRT-Auto` |
| `ValidityDays` | `90` |
| `RenewBeforeDays` | `14` |

*(If you passed `runbookContentUri` pointing to the raw URL of `deploy/runbooks/Sync-EntraBPRT.ps1`, the template already imported, published, and linked the schedule automatically.)*

---

## Step 4: Store the Service Account Credential in Key Vault

Store the dedicated cloud-only BPRT service account credential as a JSON secret named `entra-bprt-service-account`:

```bash
az keyvault secret set \
  --vault-name "kv-entrabprt-prod01" \
  --name "entra-bprt-service-account" \
  --value '{"username":"svc-bprt@contoso.onmicrosoft.com","password":"<strong-password>"}'
```

*(Alternatively, `Sync-EntraBulkTokenToKeyVault` also supports separate secrets via `-UsernameSecretName` and `-PasswordSecretName`.)*

---

## Step 5: Test the Runbook & Consume the BPRT

Trigger a test run from the Azure Portal (**Runbooks → Sync-EntraBPRT → Start**) or CLI:

```bash
az automation runbook start \
  --resource-group "$RG" \
  --automation-account-name "$AA" \
  --name Sync-EntraBPRT \
  --parameters TenantId="$TENANT_ID" VaultName="kv-entrabprt-prod01"
```

Expected job output (raw BPRT is never logged):

```text
Status        : Rotated
VaultName     : kv-entrabprt-prod01
SecretName    : entra-bprt
Username      : package_<guid>@contoso.onmicrosoft.com
PackageId     : <guid>
ExpiresUtc    : 2026-07-05 00:00:00
DaysRemaining : 89.5
SecretId      : https://kv-entrabprt-prod01.vault.azure.net/secrets/entra-bprt/<version>
```

### Consuming the BPRT from Key Vault

Grant downstream systems (provisioning pipelines, image builders, WCD automation) **Key Vault Secrets User** (`4633458b-17de-408a-b874-0445c86b69e6`) on the vault and read the `entra-bprt` secret:

```powershell
# Using EntraBPRT (with Managed Identity or bearer token):
$secret = Get-EntraKeyVaultSecret -VaultName 'kv-entrabprt-prod01' -SecretName 'entra-bprt'
$bprtValue = $secret.Value
```

```bash
# Or via Azure CLI:
az keyvault secret show --vault-name "kv-entrabprt-prod01" --name "entra-bprt" --query value -o tsv
```
