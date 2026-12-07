# SPDX-License-Identifier: AGPL-3.0-or-later

function Set-EntraKeyVaultSecret {
    <#
    .SYNOPSIS
        Stores or updates a secret in Azure Key Vault using Managed Identity or a bearer token.

    .DESCRIPTION
        Calls PUT /secrets/{secretName}?api-version=7.4 on Azure Key Vault directly using
        Invoke-RestMethod with zero Az module dependencies. Sets expiration metadata (attributes.exp)
        and optional tags so downstream consumers and automated renewal checks can inspect validity.

    .PARAMETER VaultName
        Azure Key Vault name (e.g. 'kv-entrabprt-prod') or full vault URI.

    .PARAMETER SecretName
        Name of the secret to create or update.

    .PARAMETER SecretValue
        Secret string value to store.

    .PARAMETER ExpiresUtc
        Optional UTC expiration timestamp stored in Key Vault secret attributes.exp.

    .PARAMETER ContentType
        Optional secret contentType metadata (default: 'text/plain').

    .PARAMETER Tags
        Optional hashtable of string tags to attach to the secret version.

    .PARAMETER AccessToken
        Optional pre-acquired bearer token for https://vault.azure.net.

    .PARAMETER ManagedIdentityClientId
        Optional User-Assigned Managed Identity client ID (omit for System-Assigned Managed Identity).

    .PARAMETER Cloud
        Target Microsoft cloud environment: Commercial (default) or USGov.

    .EXAMPLE
        Set-EntraKeyVaultSecret -VaultName 'kv-entrabprt-prod' -SecretName 'entra-bprt' -SecretValue $bprt.BPRT -ExpiresUtc $bprt.ExpiresUtc
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$VaultName,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$SecretName,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$SecretValue,

        [Parameter()]
        [datetime]$ExpiresUtc,

        [Parameter()]
        [string]$ContentType = 'text/plain',

        [Parameter()]
        [hashtable]$Tags,

        [Parameter()]
        [string]$AccessToken,

        [Parameter()]
        [string]$ManagedIdentityClientId,

        [Parameter()]
        [ValidateSet('Commercial', 'USGov')]
        [string]$Cloud = 'Commercial'
    )

    $cloudCfg = $script:CloudEndpoints[$Cloud]
    $vaultBase = if ($VaultName -match '^https://') {
        $VaultName.TrimEnd('/')
    }
    else {
        "https://$VaultName.$($cloudCfg.KeyVaultSuffix)"
    }

    if (-not $PSCmdlet.ShouldProcess("$vaultBase/secrets/$SecretName", 'Set Key Vault secret')) {
        return
    }

    $token = if ($AccessToken) {
        $AccessToken
    }
    else {
        Get-ManagedIdentityToken -Resource $cloudCfg.KeyVaultResource -ClientId $ManagedIdentityClientId
    }

    $payload = [ordered]@{
        value       = $SecretValue
        contentType = $ContentType
    }

    if ($PSBoundParameters.ContainsKey('ExpiresUtc')) {
        $utc = [DateTime]::SpecifyKind($ExpiresUtc.ToUniversalTime(), [DateTimeKind]::Utc)
        $payload['attributes'] = @{
            enabled = $true
            exp     = [DateTimeOffset]::new($utc).ToUnixTimeSeconds()
        }
    }

    if ($Tags -and $Tags.Count -gt 0) {
        $payload['tags'] = $Tags
    }

    $uri = "$vaultBase/secrets/$([uri]::EscapeDataString($SecretName))?api-version=7.4"
    $resp = Invoke-DrsRest -Params @{
        Method      = 'Put'
        Uri         = $uri
        Headers     = @{
            Authorization = "Bearer $token"
            Accept        = 'application/json'
        }
        ContentType = 'application/json; charset=utf-8'
        Body        = ($payload | ConvertTo-Json -Depth 6 -Compress)
    }

    [pscustomobject]@{
        PSTypeName = 'EntraBPRT.KeyVaultSecretResult'
        Name       = $SecretName
        VaultUri   = $vaultBase
        Id         = if ($resp.PSObject.Properties['id']) { [string]$resp.id } else { $null }
        ExpiresUtc = if ($PSBoundParameters.ContainsKey('ExpiresUtc')) { $ExpiresUtc.ToUniversalTime() } else { $null }
        Tags       = if ($resp.PSObject.Properties['tags']) { $resp.tags } else { $Tags }
    }
}
