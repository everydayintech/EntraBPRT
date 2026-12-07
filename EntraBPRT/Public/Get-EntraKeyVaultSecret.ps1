# SPDX-License-Identifier: AGPL-3.0-or-later

function Get-EntraKeyVaultSecret {
    <#
    .SYNOPSIS
        Reads a secret from Azure Key Vault using Managed Identity or a bearer token (zero Az module dependency).

    .DESCRIPTION
        Calls the Azure Key Vault REST API (api-version=7.4) directly using Invoke-RestMethod.
        Authenticates automatically via Azure Automation Managed Identity ($env:IDENTITY_ENDPOINT)
        or Azure IMDS when -AccessToken is not supplied.

    .PARAMETER VaultName
        Azure Key Vault name (e.g. 'kv-entrabprt-prod') or full vault URI.

    .PARAMETER SecretName
        Name of the secret to retrieve.

    .PARAMETER AccessToken
        Optional pre-acquired bearer token for https://vault.azure.net.

    .PARAMETER ManagedIdentityClientId
        Optional User-Assigned Managed Identity client ID (omit for System-Assigned Managed Identity).

    .PARAMETER Cloud
        Target Microsoft cloud environment: Commercial (default) or USGov.

    .PARAMETER AllowNotFound
        Return $null instead of throwing if the secret does not exist (HTTP 404).

    .EXAMPLE
        Get-EntraKeyVaultSecret -VaultName 'kv-entrabprt-prod' -SecretName 'entra-bprt' -AllowNotFound
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$VaultName,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$SecretName,

        [Parameter()]
        [string]$AccessToken,

        [Parameter()]
        [string]$ManagedIdentityClientId,

        [Parameter()]
        [ValidateSet('Commercial', 'USGov')]
        [string]$Cloud = 'Commercial',

        [Parameter()]
        [switch]$AllowNotFound
    )

    $cloudCfg = $script:CloudEndpoints[$Cloud]
    $vaultBase = if ($VaultName -match '^https://') {
        $VaultName.TrimEnd('/')
    }
    else {
        "https://$VaultName.$($cloudCfg.KeyVaultSuffix)"
    }

    $token = if ($AccessToken) {
        $AccessToken
    }
    else {
        Get-ManagedIdentityToken -Resource $cloudCfg.KeyVaultResource -ClientId $ManagedIdentityClientId
    }

    $uri = "$vaultBase/secrets/$([uri]::EscapeDataString($SecretName))?api-version=7.4"
    try {
        $resp = Invoke-DrsRest -Params @{
            Method  = 'Get'
            Uri     = $uri
            Headers = @{
                Authorization = "Bearer $token"
                Accept        = 'application/json'
            }
        }
    }
    catch {
        $statusCode = $null
        if ($_.Exception.PSObject.Properties['Response'] -and $null -ne $_.Exception.Response) {
            $statusCode = [int]$_.Exception.Response.StatusCode
        }
        $msg = if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
        if ($AllowNotFound -and ($statusCode -eq 404 -or $msg -like '*SecretNotFound*' -or $msg -like '*404*')) {
            return $null
        }
        throw "Failed to read Key Vault secret '$SecretName' from '$vaultBase': $msg"
    }

    $attrs = if ($resp.PSObject.Properties['attributes']) { $resp.attributes } else { $null }
    $expUtc = if ($attrs -and $attrs.PSObject.Properties['exp'] -and $null -ne $attrs.exp) {
        [DateTimeOffset]::FromUnixTimeSeconds([long]$attrs.exp).UtcDateTime
    }
    else { $null }
    $createdUtc = if ($attrs -and $attrs.PSObject.Properties['created'] -and $null -ne $attrs.created) {
        [DateTimeOffset]::FromUnixTimeSeconds([long]$attrs.created).UtcDateTime
    }
    else { $null }
    $updatedUtc = if ($attrs -and $attrs.PSObject.Properties['updated'] -and $null -ne $attrs.updated) {
        [DateTimeOffset]::FromUnixTimeSeconds([long]$attrs.updated).UtcDateTime
    }
    else { $null }

    [pscustomobject]@{
        PSTypeName  = 'EntraBPRT.KeyVaultSecret'
        Name        = $SecretName
        Value       = [string]$resp.value
        ContentType = if ($resp.PSObject.Properties['contentType']) { $resp.contentType } else { $null }
        Enabled     = if ($attrs -and $attrs.PSObject.Properties['enabled']) { [bool]$attrs.enabled } else { $true }
        ExpiresUtc  = $expUtc
        CreatedUtc  = $createdUtc
        UpdatedUtc  = $updatedUtc
        Tags        = if ($resp.PSObject.Properties['tags']) { $resp.tags } else { $null }
        Id          = if ($resp.PSObject.Properties['id']) { [string]$resp.id } else { $null }
    }
}
