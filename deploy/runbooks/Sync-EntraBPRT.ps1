# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 J. Ammann & A. Tuor
# AI Disclosure: 0rwx.com AI:W (https://0rwx.com)

<#
.SYNOPSIS
    Azure Automation Account PowerShell 7.2 runbook that keeps an Entra ID BPRT fresh in Azure Key Vault.

.DESCRIPTION
    Authenticates to Azure Key Vault using the Automation Account's Managed Identity (zero Az module
    dependencies), checks whether the existing BPRT secret expires within -RenewBeforeDays, and when
    needed reads the dedicated cloud-only BPRT service account credential from Key Vault, mints a new
    90-day BPRT via EntraBPRT, and stores it back into Key Vault without logging the secret token.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$TenantId,

    [Parameter(Mandatory)]
    [string]$VaultName,

    [Parameter()]
    [string]$SecretName = 'entra-bprt',

    [Parameter()]
    [string]$CredentialSecretName = 'entra-bprt-service-account',

    [Parameter()]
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
    [ValidateSet('Commercial', 'USGov')]
    [string]$Cloud = 'Commercial',

    [Parameter()]
    [bool]$Force = $false
)

$ErrorActionPreference = 'Stop'

Import-Module -Name EntraBPRT -ErrorAction Stop

$syncParams = @{
    TenantId             = $TenantId
    VaultName            = $VaultName
    SecretName           = $SecretName
    CredentialSecretName = $CredentialSecretName
    PackageName          = $PackageName
    ValidityDays         = $ValidityDays
    RenewBeforeDays      = $RenewBeforeDays
    Cloud                = $Cloud
    Verbose              = $true
}

if (-not [string]::IsNullOrWhiteSpace($ManagedIdentityClientId)) {
    $syncParams['ManagedIdentityClientId'] = $ManagedIdentityClientId
}
if ($Force) {
    $syncParams['Force'] = $true
}

$result = Sync-EntraBulkTokenToKeyVault @syncParams

# Emit safe, non-secret status summary to Azure Automation job output
$result | Select-Object Status, VaultName, SecretName, Username, PackageId, ExpiresUtc, DaysRemaining, SecretId | Format-List
