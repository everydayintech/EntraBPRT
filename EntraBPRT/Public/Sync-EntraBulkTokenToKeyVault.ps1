# SPDX-License-Identifier: AGPL-3.0-or-later

function Sync-EntraBulkTokenToKeyVault {
    <#
    .SYNOPSIS
        Refreshes a Bulk Enrollment Token (BPRT) and stores it in Azure Key Vault using Managed Identity.

    .DESCRIPTION
        Designed for scheduled Azure Automation Account runbooks (zero Az module dependency):
          1. Checks the existing BPRT secret's expiration date in Key Vault via Managed Identity.
             If it remains valid for more than -RenewBeforeDays (and -Force is not set), skips rotation.
          2. Reads the dedicated cloud-only BPRT service account credential from Key Vault via Managed Identity
             (either a single JSON secret {"username":"...","password":"..."} or separate username/password secrets),
             or uses a directly passed -Credential.
          3. Acquires a DRS token via ROPC (Get-EntraDrsToken) and creates a fresh BPRT (New-EntraBulkToken)
             valid for up to 90 days from UTC date.
          4. Writes the BPRT into Azure Key Vault with expiration attributes and package metadata tags,
             never printing the secret token value to job output.

    .PARAMETER TenantId
        Entra ID tenant GUID or domain name.

    .PARAMETER VaultName
        Target Azure Key Vault name (or full vault URI) where the BPRT and credentials are stored.

    .PARAMETER SecretName
        Key Vault secret name where the BPRT will be stored (default: 'entra-bprt').

    .PARAMETER CredentialSecretName
        Key Vault secret name holding JSON {"username":"...","password":"..."} for the BPRT service account
        (default: 'entra-bprt-service-account').

    .PARAMETER UsernameSecretName
        Alternative to -CredentialSecretName: Key Vault secret name holding the service account UPN.

    .PARAMETER PasswordSecretName
        Alternative to -CredentialSecretName: Key Vault secret name holding the service account password.

    .PARAMETER Credential
        Optional direct PSCredential instead of reading service account credentials from Key Vault.

    .PARAMETER PackageName
        Display name for the created Entra ID package_<guid> account (default: 'EntraBPRT-Auto').

    .PARAMETER ValidityDays
        Requested token lifetime in days from UTC date (1..90, default: 90).

    .PARAMETER RenewBeforeDays
        Rotate the BPRT only when the existing Key Vault secret expires within this many days (default: 14).

    .PARAMETER ManagedIdentityClientId
        Optional User-Assigned Managed Identity client ID (omit for System-Assigned Managed Identity).

    .PARAMETER KeyVaultAccessToken
        Optional pre-acquired Key Vault bearer token (for local testing outside Azure).

    .PARAMETER Cloud
        Target Microsoft cloud environment: Commercial (default) or USGov.

    .PARAMETER Force
        Force rotation even if the existing secret in Key Vault is not yet within -RenewBeforeDays.

    .EXAMPLE
        # Inside an Azure Automation Account PowerShell 7.2 runbook with System-Assigned Managed Identity:
        Import-Module EntraBPRT
        Sync-EntraBulkTokenToKeyVault -TenantId $tenantId -VaultName 'kv-entrabprt-prod'
    #>
    [CmdletBinding(DefaultParameterSetName = 'JsonCredentialSecret', SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$TenantId,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$VaultName,

        [Parameter()]
        [ValidateNotNullOrEmpty()]
        [string]$SecretName = 'entra-bprt',

        [Parameter(ParameterSetName = 'JsonCredentialSecret')]
        [ValidateNotNullOrEmpty()]
        [string]$CredentialSecretName = 'entra-bprt-service-account',

        [Parameter(ParameterSetName = 'SplitCredentialSecrets', Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$UsernameSecretName,

        [Parameter(ParameterSetName = 'SplitCredentialSecrets', Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$PasswordSecretName,

        [Parameter(ParameterSetName = 'DirectCredential', Mandatory)]
        [pscredential]$Credential,

        [Parameter()]
        [ValidateLength(1, 256)]
        [string]$PackageName = 'EntraBPRT-Auto',

        [Parameter()]
        [ValidateRange(1, 90)]
        [int]$ValidityDays = 90,

        [Parameter()]
        [ValidateRange(0, 89)]
        [int]$RenewBeforeDays = 14,

        [Parameter()]
        [string]$ManagedIdentityClientId,

        [Parameter()]
        [string]$KeyVaultAccessToken,

        [Parameter()]
        [ValidateSet('Commercial', 'USGov')]
        [string]$Cloud = 'Commercial',

        [Parameter()]
        [switch]$Force
    )

    $cloudCfg = $script:CloudEndpoints[$Cloud]
    $kvToken = if ($KeyVaultAccessToken) {
        $KeyVaultAccessToken
    }
    else {
        Get-ManagedIdentityToken -Resource $cloudCfg.KeyVaultResource -ClientId $ManagedIdentityClientId
    }

    # 1) Check existing BPRT secret expiry to avoid unnecessary package_<guid> churn
    if (-not $Force) {
        $existing = Get-EntraKeyVaultSecret -VaultName $VaultName -SecretName $SecretName -AccessToken $kvToken -Cloud $Cloud -AllowNotFound
        if ($existing -and $existing.Enabled -and $existing.ExpiresUtc) {
            $daysLeft = ($existing.ExpiresUtc - [DateTime]::UtcNow).TotalDays
            if ($daysLeft -gt $RenewBeforeDays) {
                Write-Verbose ("Existing secret '{0}' expires on {1} ({2:N1} days remaining > {3}d threshold). Skipping rotation." -f $SecretName, $existing.ExpiresUtc.ToString('u'), $daysLeft, $RenewBeforeDays)
                return [pscustomobject]@{
                    PSTypeName        = 'EntraBPRT.SyncResult'
                    Status            = 'Skipped'
                    VaultName         = $VaultName
                    SecretName        = $SecretName
                    Username          = if ($existing.Tags -and $existing.Tags.PSObject.Properties['PackageUsername']) { $existing.Tags.PackageUsername } else { $null }
                    PackageId         = if ($existing.Tags -and $existing.Tags.PSObject.Properties['PackageId']) { $existing.Tags.PackageId } else { $null }
                    ExpiresUtc        = $existing.ExpiresUtc
                    DaysRemaining     = [Math]::Round($daysLeft, 1)
                    SecretId          = $existing.Id
                }
            }
        }
    }

    # 2) Resolve BPRT service account credential
    $serviceCred = switch ($PSCmdlet.ParameterSetName) {
        'DirectCredential' {
            $Credential
        }
        'SplitCredentialSecrets' {
            $uSec = Get-EntraKeyVaultSecret -VaultName $VaultName -SecretName $UsernameSecretName -AccessToken $kvToken -Cloud $Cloud
            $pSec = Get-EntraKeyVaultSecret -VaultName $VaultName -SecretName $PasswordSecretName -AccessToken $kvToken -Cloud $Cloud
            $secPwd = ConvertTo-SecureString -String $pSec.Value -AsPlainText -Force
            [pscredential]::new($uSec.Value, $secPwd)
        }
        default {
            $credSec = Get-EntraKeyVaultSecret -VaultName $VaultName -SecretName $CredentialSecretName -AccessToken $kvToken -Cloud $Cloud
            $parsed = $credSec.Value | ConvertFrom-Json
            if (-not ($parsed.username -and $parsed.password)) {
                throw "Key Vault secret '$CredentialSecretName' must be JSON with 'username' and 'password' properties."
            }
            $secPwd = ConvertTo-SecureString -String ([string]$parsed.password) -AsPlainText -Force
            [pscredential]::new([string]$parsed.username, $secPwd)
        }
    }

    if (-not $PSCmdlet.ShouldProcess("$VaultName/secrets/$SecretName", "Mint ${ValidityDays}-day BPRT and store in Key Vault")) {
        return
    }

    # 3) Acquire DRS token (ROPC, password-only) and mint fresh BPRT
    $drsToken = Get-EntraDrsToken -Tenant $TenantId -Credential $serviceCred -Cloud $Cloud
    $expiresUtc = [DateTime]::UtcNow.Date.AddDays($ValidityDays)
    $bprt = New-EntraBulkToken -AccessToken $drsToken -Name $PackageName -Expires $expiresUtc -Cloud $Cloud

    # 4) Persist BPRT + metadata to Key Vault (do not expose raw BPRT in return summary)
    $tags = @{
        ManagedBy       = 'EntraBPRT'
        PackageId       = $bprt.PackageId.ToString()
        PackageUsername = $bprt.Username
        TenantId        = $TenantId
        CreatedUtc      = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture)
        ExpiresUtc      = $bprt.ExpiresUtc.ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture)
    }

    $stored = Set-EntraKeyVaultSecret `
        -VaultName $VaultName `
        -SecretName $SecretName `
        -SecretValue $bprt.BPRT `
        -ExpiresUtc $bprt.ExpiresUtc `
        -ContentType 'application/vnd.ms-entra-bprt' `
        -Tags $tags `
        -AccessToken $kvToken `
        -Cloud $Cloud

    [pscustomobject]@{
        PSTypeName    = 'EntraBPRT.SyncResult'
        Status        = 'Rotated'
        VaultName     = $VaultName
        SecretName    = $SecretName
        Username      = $bprt.Username
        PackageId     = $bprt.PackageId.ToString()
        ExpiresUtc    = $bprt.ExpiresUtc
        DaysRemaining = [Math]::Round(($bprt.ExpiresUtc - [DateTime]::UtcNow).TotalDays, 1)
        SecretId      = $stored.Id
    }
}
