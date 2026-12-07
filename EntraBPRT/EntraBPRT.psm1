# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 J. Ammann & A. Tuor

Set-StrictMode -Version Latest

# Empirically verified Entra ID hard ceiling (measured from UTC date; >90d returns AADSTS901142)
$script:MaxBulkTokenDays = 90

$script:CloudEndpoints = @{
    Commercial = @{
        LoginBase        = 'https://login.microsoftonline.com'
        DrsResource      = 'urn:ms-drs:enterpriseregistration.windows.net'
        KeyVaultSuffix   = 'vault.azure.net'
        KeyVaultResource = 'https://vault.azure.net'
    }
    USGov      = @{
        LoginBase        = 'https://login.microsoftonline.us'
        DrsResource      = 'urn:ms-drs:enterpriseregistration.microsoftonline.us'
        KeyVaultSuffix   = 'vault.usgovcloudapi.net'
        KeyVaultResource = 'https://vault.usgovcloudapi.net'
    }
}

$script:ClientPresets = @{
    AADPowerShell = '1b730954-1685-4b74-9bfd-dac224a7b894'
    WCD           = 'de0853a1-ab20-47bd-990b-71ad5077ac7b'
    AADJCSP       = 'b90d5b8f-5503-4153-b545-b31cecfaece2'
    Broker        = '29d9ed98-a469-4536-ade2-f981bc1d605e'
}

# Injectable hooks for unit testing (null in production)
$script:RestInvoker = $null
$script:SleepHandler = $null

foreach ($folder in @('Private', 'Public')) {
    $dir = Join-Path -Path $PSScriptRoot -ChildPath $folder
    if (Test-Path -LiteralPath $dir) {
        Get-ChildItem -Path $dir -Filter '*.ps1' -File | Sort-Object Name | ForEach-Object {
            . $_.FullName
        }
    }
}

Export-ModuleMember -Function @(
    'Get-EntraDrsToken'
    'New-EntraBulkToken'
    'Get-EntraKeyVaultSecret'
    'Set-EntraKeyVaultSecret'
    'Sync-EntraBulkTokenToKeyVault'
)
