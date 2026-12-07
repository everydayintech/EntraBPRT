# SPDX-License-Identifier: AGPL-3.0-or-later

function Get-ManagedIdentityToken {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter()]
        [string]$Resource = 'https://vault.azure.net',

        [Parameter()]
        [string]$ClientId
    )

    $encodedResource = [uri]::EscapeDataString($Resource)
    $clientQuery = if ($ClientId) { "&client_id=$([uri]::EscapeDataString($ClientId))" } else { '' }

    # 1) Azure Automation / App Service Managed Identity endpoint
    if (-not [string]::IsNullOrWhiteSpace($env:IDENTITY_ENDPOINT) -and -not [string]::IsNullOrWhiteSpace($env:IDENTITY_HEADER)) {
        $uri = "$($env:IDENTITY_ENDPOINT)?resource=$encodedResource&api-version=2019-08-01$clientQuery"
        $resp = Invoke-DrsRest -Params @{
            Method  = 'Get'
            Uri     = $uri
            Headers = @{ 'X-IDENTITY-HEADER' = $env:IDENTITY_HEADER }
        }
        if (-not $resp.access_token) {
            throw "Managed Identity endpoint returned no access_token for resource '$Resource'."
        }
        return [string]$resp.access_token
    }

    # 2) Azure VM / Arc IMDS endpoint fallback
    $imdsUri = "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=$encodedResource$clientQuery"
    try {
        $resp = Invoke-DrsRest -Params @{
            Method  = 'Get'
            Uri     = $imdsUri
            Headers = @{ Metadata = 'true' }
        }
    }
    catch {
        throw "Unable to acquire Managed Identity token for '$Resource'. Ensure this command runs in an Azure Automation Account (with Managed Identity enabled) or Azure VM, or pass -AccessToken explicitly. Details: $($_.Exception.Message)"
    }

    if (-not $resp.access_token) {
        throw "IMDS endpoint returned no access_token for resource '$Resource'."
    }

    return [string]$resp.access_token
}
