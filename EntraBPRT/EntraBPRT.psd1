@{
    RootModule           = 'EntraBPRT.psm1'
    ModuleVersion        = '1.0.0'
    CompatiblePSEditions = @('Core', 'Desktop')
    GUID                 = '7f4e9c12-3b6a-4d8e-9a21-6c5f8b3d1e04'
    Author               = 'J. Ammann & A. Tuor'
    CompanyName          = 'Community'
    Copyright            = '(c) 2026 J. Ammann & A. Tuor. Licensed under GNU AGPLv3 (AGPL-3.0-or-later).'
    Description          = 'Zero-dependency PowerShell module for creating Microsoft Entra ID Bulk Enrollment Tokens (BPRT) and automating rotation into Azure Key Vault using Azure Automation Managed Identity.'
    PowerShellVersion    = '5.1'
    FunctionsToExport    = @(
        'Get-EntraDrsToken'
        'New-EntraBulkToken'
        'Get-EntraKeyVaultSecret'
        'Set-EntraKeyVaultSecret'
        'Sync-EntraBulkTokenToKeyVault'
    )
    CmdletsToExport      = @()
    VariablesToExport    = @()
    AliasesToExport      = @()
    FileList             = @(
        'EntraBPRT.psd1'
        'EntraBPRT.psm1'
        'LICENSE'
        'en-US/about_EntraBPRT.help.txt'
        'Private/ConvertFrom-JwtPayload.ps1'
        'Private/Get-BulkTokenErrorInfo.ps1'
        'Private/Get-ManagedIdentityToken.ps1'
        'Private/Invoke-DrsRest.ps1'
        'Private/Resolve-ExpiryDate.ps1'
        'Public/Get-EntraDrsToken.ps1'
        'Public/New-EntraBulkToken.ps1'
        'Public/Get-EntraKeyVaultSecret.ps1'
        'Public/Set-EntraKeyVaultSecret.ps1'
        'Public/Sync-EntraBulkTokenToKeyVault.ps1'
    )
    PrivateData          = @{
        PSData = @{
            Tags                       = @(
                'Entra'
                'EntraID'
                'AzureAD'
                'BPRT'
                'BulkEnrollment'
                'Intune'
                'Autopilot'
                'KeyVault'
                'AzureAutomation'
                'ManagedIdentity'
                'AI-W'
            )
            LicenseUri                 = 'https://www.gnu.org/licenses/agpl-3.0.en.html'
            ProjectUri                 = 'https://github.com/everydayintech/EntraBPRT'
            RequireLicenseAcceptance   = $false
            ReleaseNotes               = @'
1.0.0
- Initial PowerShell Gallery release of EntraBPRT (GNU AGPLv3, 0rwx AI:W).
- Pure Invoke-RestMethod BPRT creation (Get-EntraDrsToken, New-EntraBulkToken) with zero external module dependencies.
- Enforces Entra ID's live 90-day UTC ceiling (avoiding AADSTS901142 and midnight timezone off-by-one bugs).
- Pre-flight JWT validation with FIDO2/Passkey/TAP (AADSTS135010) and app-only warnings.
- Session cookie affinity (-WebSession), URL-encoded flowToken, fresh-PackageId retry (avoiding AADSTS90202).
- Built-in Azure Automation Managed Identity + Azure Key Vault helpers (Get-EntraKeyVaultSecret, Set-EntraKeyVaultSecret, Sync-EntraBulkTokenToKeyVault).
- Full conceptual help (Get-Help about_EntraBPRT) plus Bicep/ARM deployment templates.
'@
        }
    }
}
