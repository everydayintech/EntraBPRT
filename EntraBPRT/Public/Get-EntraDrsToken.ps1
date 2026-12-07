# SPDX-License-Identifier: AGPL-3.0-or-later

function Get-EntraDrsToken {
    <#
    .SYNOPSIS
        Acquires a Microsoft Entra Device Registration Service (DRS) access token for BPRT creation.

    .DESCRIPTION
        Acquires an OAuth2 access token scoped to the Microsoft Entra Device Registration Service
        (urn:ms-drs:enterpriseregistration.windows.net) using either:
          - ServiceAccount (ROPC, recommended for automation / Azure Automation Account):
            Authenticates a dedicated cloud-native service account with username + password (amr=[pwd]).
          - DeviceCode (interactive testing):
            Prompts for browser device code login. Note: sign in with password + non-FIDO MFA;
            FIDO2/Passkey/TAP tokens (amr containing fido/ngcmfa/tap) are rejected by Entra's
            /webapp/bulkaadjtoken endpoint with AADSTS240004 / AADSTS135010.

    .PARAMETER Tenant
        Entra ID tenant GUID or domain name (default: 'common').

    .PARAMETER Credential
        PSCredential of a cloud-native service account with Cloud Device Administrator or Intune
        Administrator role, included in "Users may join devices to Microsoft Entra" and excluded
        from MFA enforcement on DRS.

    .PARAMETER UseDeviceCode
        Use OAuth2 Device Code flow for interactive authentication.

    .PARAMETER ClientPreset
        First-party Microsoft public client preset: AADPowerShell (default), WCD, AADJCSP, or Broker.

    .PARAMETER ClientId
        Optional explicit client_id GUID overriding -ClientPreset.

    .PARAMETER Cloud
        Target Microsoft cloud environment: Commercial (default) or USGov.

    .PARAMETER AsRawObject
        Return the full OAuth2 token response object instead of only the access_token string.

    .EXAMPLE
        $cred = Get-Credential
        Get-EntraDrsToken -Tenant 'contoso.onmicrosoft.com' -Credential $cred | New-EntraBulkToken -Name 'Autopilot-Prod'

    .EXAMPLE
        $token = Get-EntraDrsToken -Tenant '2fbe9794-e7c6-4289-a08c-81efc9e244cc' -UseDeviceCode
    #>
    [CmdletBinding(DefaultParameterSetName = 'DeviceCode')]
    [OutputType([string], [pscustomobject])]
    param(
        [Parameter()]
        [ValidateNotNullOrEmpty()]
        [string]$Tenant = 'common',

        [Parameter(ParameterSetName = 'ServiceAccount', Mandatory)]
        [pscredential]$Credential,

        [Parameter(ParameterSetName = 'DeviceCode')]
        [switch]$UseDeviceCode,

        [Parameter()]
        [ValidateSet('AADPowerShell', 'WCD', 'AADJCSP', 'Broker')]
        [string]$ClientPreset = 'AADPowerShell',

        [Parameter()]
        [string]$ClientId,

        [Parameter()]
        [ValidateSet('Commercial', 'USGov')]
        [string]$Cloud = 'Commercial',

        [Parameter()]
        [switch]$AsRawObject
    )

    $cloudCfg = $script:CloudEndpoints[$Cloud]
    $effectiveClientId = if ($ClientId) { $ClientId } else { $script:ClientPresets[$ClientPreset] }

    if ($PSCmdlet.ParameterSetName -eq 'ServiceAccount') {
        try {
            $tokenResponse = Invoke-DrsRest -Params @{
                Method      = 'Post'
                Uri         = "$($cloudCfg.LoginBase)/$Tenant/oauth2/token"
                ContentType = 'application/x-www-form-urlencoded'
                Body        = @{
                    grant_type = 'password'
                    resource   = $cloudCfg.DrsResource
                    client_id  = $effectiveClientId
                    username   = $Credential.UserName
                    password   = $Credential.GetNetworkCredential().Password
                }
            }
        }
        catch {
            $rawErr = if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
            $parsed = $null
            try { $parsed = $rawErr | ConvertFrom-Json } catch {}
            if ($parsed -and $parsed.PSObject.Properties['error_description'] -and $parsed.error_description) {
                $info = Get-BulkTokenErrorInfo -ErrorCode ([string]$parsed.error) -ErrorDescription ([string]$parsed.error_description)
                $hintBlock = if ($info.Hints.Count -gt 0) { "`n`n" + ($info.Hints -join "`n") } else { '' }
                throw "DRS ROPC token acquisition failed ($($parsed.error)): $($parsed.error_description)$hintBlock"
            }
            throw
        }

        if ($AsRawObject) { return $tokenResponse }
        return [string]$tokenResponse.access_token
    }

    # DeviceCode interactive flow
    $dc = Invoke-DrsRest -Params @{
        Method      = 'Post'
        Uri         = "$($cloudCfg.LoginBase)/$Tenant/oauth2/devicecode?api-version=1.0"
        ContentType = 'application/x-www-form-urlencoded'
        Body        = @{
            resource  = $cloudCfg.DrsResource
            client_id = $effectiveClientId
        }
    }

    $promptMsg = if ($dc.PSObject.Properties['message'] -and $dc.message) {
        $dc.message
    }
    else {
        "Open $($dc.verification_url) and enter code $($dc.user_code) to authenticate."
    }
    Write-Host "`n$promptMsg`n" -ForegroundColor Yellow

    $interval = if ($dc.PSObject.Properties['interval'] -and [int]$dc.interval -gt 0) { [int]$dc.interval } else { 5 }
    $expiresIn = if ($dc.PSObject.Properties['expires_in'] -and [int]$dc.expires_in -gt 0) { [int]$dc.expires_in } else { 900 }
    $deadline = [DateTime]::UtcNow.AddSeconds($expiresIn)
    $tokenResponse = $null

    while ([DateTime]::UtcNow -lt $deadline) {
        Wait-DrsDelay -Seconds $interval
        try {
            $tokenResponse = Invoke-DrsRest -Params @{
                Method      = 'Post'
                Uri         = "$($cloudCfg.LoginBase)/$Tenant/oauth2/token?api-version=1.0"
                ContentType = 'application/x-www-form-urlencoded'
                Body        = @{
                    grant_type = 'device_code'
                    resource   = $cloudCfg.DrsResource
                    client_id  = $effectiveClientId
                    code       = $dc.device_code
                }
            }
            if ($tokenResponse -and $tokenResponse.PSObject.Properties['access_token'] -and $tokenResponse.access_token) {
                break
            }
        }
        catch {
            $rawErr = if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
            $errObj = $null
            try { $errObj = $rawErr | ConvertFrom-Json } catch {}
            $oauthErr = if ($errObj -and $errObj.PSObject.Properties['error']) { [string]$errObj.error } else { '' }

            if ($oauthErr -eq 'authorization_pending') { continue }
            if ($oauthErr -eq 'slow_down') { $interval += 5; continue }
            if ($oauthErr -eq 'expired_token') { throw 'Device code expired before sign-in completed.' }

            if ($errObj -and $errObj.PSObject.Properties['error_description'] -and $errObj.error_description) {
                throw "Device code authentication failed ($oauthErr): $($errObj.error_description)"
            }
            throw
        }
    }

    if (-not ($tokenResponse -and $tokenResponse.PSObject.Properties['access_token'] -and $tokenResponse.access_token)) {
        throw 'Device code authentication timed out.'
    }

    if ($AsRawObject) { return $tokenResponse }
    return [string]$tokenResponse.access_token
}
