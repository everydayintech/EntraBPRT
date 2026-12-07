# SPDX-License-Identifier: AGPL-3.0-or-later

function New-EntraBulkToken {
    <#
    .SYNOPSIS
        Creates a Microsoft Entra Bulk Enrollment Token (BPRT) via the public DRS web endpoints.

    .DESCRIPTION
        Calls Microsoft Entra ID's bulk AADJ token endpoints (/webapp/bulkaadjtoken/begin and /poll)
        using pure Invoke-RestMethod with zero external dependencies.

        Incorporates all empirically verified constraints:
          - Maximum lifetime is 90 days from the current UTC date (default: UTC+90d; >90d returns AADSTS901142).
          - Preserves HTTP session cookies (-WebSession) and URL-encodes flowToken across /begin -> /poll.
          - Pre-flight validates JWT audience, expiration, app-only tokens, and FIDO2/Passkey/TAP amr claims
            (which cause AADSTS240004 / AADSTS135010 even if pwd is also in amr).
          - Never re-polls finalized CompleteError flowTokens and generates a fresh PackageId on retry
            unless -PackageId was explicitly pinned (reusing an existing PackageId triggers AADSTS90202).

    .PARAMETER AccessToken
        Bearer access token with audience urn:ms-drs:enterpriseregistration.windows.net
        (accepts pipeline input from Get-EntraDrsToken).

    .PARAMETER Name
        Display name for the created package_<guid> bulk enrollment user in Entra ID.

    .PARAMETER Expires
        Token expiration date. Defaults to the Entra ID maximum of 90 days from the current UTC date.
        Values beyond UTC+90 days are capped with a warning unless -StrictExpiry is specified.

    .PARAMETER StrictExpiry
        Throw an error instead of capping when -Expires exceeds 90 days from the current UTC date.

    .PARAMETER PackageId
        Optional explicit GUID for the bulk enrollment package. Omit to generate a fresh GUID
        (recommended; Entra ID returns AADSTS90202 when reusing an existing PackageId).

    .PARAMETER OutputPath
        Optional directory path where the raw BPRT JSON payload (<upn>-BPRT.json) will be saved.
        When omitted, nothing is written to disk.

    .PARAMETER Cloud
        Target Microsoft cloud environment: Commercial (default) or USGov.

    .PARAMETER InitialDelaySeconds
        Seconds to wait between /begin and the first /poll (default: 3).

    .PARAMETER PollIntervalSeconds
        Seconds to wait between polls while state is Started/InProgress (default: 2).

    .PARAMETER MaxPollAttempts
        Maximum number of poll iterations per /begin attempt (default: 15).

    .PARAMETER MaxRetries
        Maximum number of retry attempts on retryable errors (default: 1).

    .PARAMETER UserAgent
        User-Agent header sent to Entra ID (defaults to a standard Windows desktop UA).

    .PARAMETER Force
        Bypass pre-flight audience validation on -AccessToken.

    .EXAMPLE
        Get-EntraDrsToken -Tenant $tenantId -Credential $cred | New-EntraBulkToken -Name 'Autopilot-Prod'

    .EXAMPLE
        $bprt = New-EntraBulkToken -AccessToken $token -Name 'Kiosk-Rollout' -OutputPath './tokens'
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, ValueFromPipeline)]
        [ValidateNotNullOrEmpty()]
        [string]$AccessToken,

        [Parameter()]
        [ValidateLength(1, 256)]
        [string]$Name,

        [Parameter()]
        [datetime]$Expires = ([DateTime]::UtcNow.Date.AddDays($script:MaxBulkTokenDays)),

        [Parameter()]
        [switch]$StrictExpiry,

        [Parameter()]
        [guid]$PackageId = [guid]::NewGuid(),

        [Parameter()]
        [string]$OutputPath,

        [Parameter()]
        [ValidateSet('Commercial', 'USGov')]
        [string]$Cloud = 'Commercial',

        [Parameter()]
        [ValidateRange(0, 120)]
        [int]$InitialDelaySeconds = 3,

        [Parameter()]
        [ValidateRange(1, 60)]
        [int]$PollIntervalSeconds = 2,

        [Parameter()]
        [ValidateRange(1, 120)]
        [int]$MaxPollAttempts = 15,

        [Parameter()]
        [ValidateRange(0, 5)]
        [int]$MaxRetries = 1,

        [Parameter()]
        [string]$UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)',

        [Parameter()]
        [switch]$Force
    )

    process {
        $cloudCfg = $script:CloudEndpoints[$Cloud]
        $resolvedExpiry = Resolve-ExpiryDate -Expires $Expires -ClampToMax:(-not $StrictExpiry)

        # Pre-flight inspect caller JWT claims
        $callerSummary = 'unknown'
        $tenantId = $null
        try {
            $claims = ConvertFrom-JwtPayload -Jwt $AccessToken
            $aud = if ($claims.PSObject.Properties['aud']) { [string]$claims.aud } else { '' }
            if (-not $Force -and $aud -and ($aud.TrimEnd('/') -ne $cloudCfg.DrsResource)) {
                throw "AccessToken audience '$aud' does not match required DRS resource '$($cloudCfg.DrsResource)'. Acquire a DRS token with Get-EntraDrsToken or pass -Force."
            }

            if ($claims.PSObject.Properties['exp'] -and $claims.exp) {
                $expUtc = [DateTimeOffset]::FromUnixTimeSeconds([long]$claims.exp).UtcDateTime
                if ($expUtc -le [DateTime]::UtcNow.AddSeconds(30)) {
                    throw "AccessToken expired at $($expUtc.ToString('u')). Acquire a fresh token and retry."
                }
            }

            $tenantId = if ($claims.PSObject.Properties['tid']) { [string]$claims.tid } else { $null }
            $callerUpn = if ($claims.PSObject.Properties['upn'] -and $claims.upn) {
                [string]$claims.upn
            }
            elseif ($claims.PSObject.Properties['unique_name'] -and $claims.unique_name) {
                [string]$claims.unique_name
            }
            else {
                '<app-only/no-upn>'
            }

            [string[]]$amrItems = if ($claims.PSObject.Properties['amr'] -and $claims.amr) { @($claims.amr) } else { @() }
            $amrText = if ($amrItems.Count -gt 0) { $amrItems -join ',' } else { '<none>' }
            $appId = if ($claims.PSObject.Properties['appid']) { [string]$claims.appid } else { '<unknown>' }
            $callerSummary = "upn=$callerUpn tid=$tenantId appid=$appId amr=[$amrText]"
            Write-Verbose "Caller token claims: $callerSummary"

            if ($callerUpn -eq '<app-only/no-upn>') {
                Write-Warning 'AccessToken has no UPN claim (app-only token). The /webapp/bulkaadjtoken endpoint requires a user sign-in context (e.g. cloud service account via ROPC).'
            }
            if (($amrItems -contains 'fido') -or ($amrItems -contains 'ngcmfa') -or ($amrItems -contains 'tap')) {
                Write-Warning "AccessToken amr=[$amrText] includes FIDO2/passwordless/TAP. Entra ID's /webapp/bulkaadjtoken endpoint rejects FIDO2/passwordless tokens with AADSTS240004/AADSTS135010 — authenticate with password (ROPC or password + non-FIDO MFA)."
            }
        }
        catch {
            if ($_.Exception.Message -like 'AccessToken*') { throw }
            Write-Verbose "Could not decode AccessToken JWT claims: $($_.Exception.Message)"
        }

        $targetLabel = if ($Name) { $Name } else { "package_$PackageId" }
        if (-not $PSCmdlet.ShouldProcess("Entra ID bulk enrollment token '$targetLabel' (expires $($resolvedExpiry.ExpiresUtc.ToString('yyyy-MM-dd')))", 'Create BPRT')) {
            return
        }

        $headers = @{
            Authorization = "Bearer $AccessToken"
            Accept        = 'application/json'
            'User-Agent'  = $UserAgent
        }

        $packageIdPinned = $PSBoundParameters.ContainsKey('PackageId')
        $currentPid = $PackageId
        $totalAttempts = $MaxRetries + 1
        $attemptsMade = 0
        $details = $null
        $lastInfo = $null
        $errorHistory = [System.Collections.ArrayList]::new()

        for ($attempt = 1; $attempt -le $totalAttempts; $attempt++) {
            $attemptsMade = $attempt
            if ($attempt -gt 1 -and -not $packageIdPinned) {
                $currentPid = [guid]::NewGuid()
            }

            $effectiveName = if ([string]::IsNullOrWhiteSpace($Name)) { "package_$currentPid" } else { $Name }
            $beginBody = ([ordered]@{
                pid  = $currentPid.ToString()
                name = $effectiveName
                exp  = $resolvedExpiry.Formatted
            } | ConvertTo-Json -Compress)

            Write-Verbose "Attempt $attempt/${totalAttempts}: POST /webapp/bulkaadjtoken/begin (pid=$currentPid, name=$effectiveName, exp=$($resolvedExpiry.Formatted))"

            $webSession = [Microsoft.PowerShell.Commands.WebRequestSession]::new()
            $begin = Invoke-DrsRest -Params @{
                Method      = 'Post'
                Uri         = "$($cloudCfg.LoginBase)/webapp/bulkaadjtoken/begin"
                Body        = $beginBody
                Headers     = $headers
                ContentType = 'application/json; charset=utf-8'
                WebSession  = $webSession
            }

            $beginState = if ($begin.PSObject.Properties['state']) { [string]$begin.state } else { '' }
            if ($beginState -like '*Error*') {
                $errObj = if ($begin.resultData -is [string]) { $begin.resultData | ConvertFrom-Json } else { $begin.resultData }
                $errCode = if ($errObj -and $errObj.PSObject.Properties['error']) { [string]$errObj.error } else { '' }
                $errDesc = if ($errObj -and $errObj.PSObject.Properties['error_description']) { [string]$errObj.error_description } else { "state=$beginState" }
                $lastInfo = Get-BulkTokenErrorInfo -ErrorCode $errCode -ErrorDescription $errDesc
                [void]$errorHistory.Add("Attempt $attempt /begin: error=$($lastInfo.ErrorCode) desc=$($lastInfo.ErrorDescription)")

                if ($lastInfo.IsRetryable -and $attempt -lt $totalAttempts) {
                    Write-Warning "Attempt $attempt/$totalAttempts /begin failed ($($lastInfo.ErrorCode)): $($lastInfo.ErrorDescription). Retrying..."
                    Wait-DrsDelay -Seconds ([Math]::Max(3, $InitialDelaySeconds * $attempt))
                    continue
                }
                break
            }

            $flowToken = if ($begin.PSObject.Properties['flowToken']) { [string]$begin.flowToken } else { '' }
            if ([string]::IsNullOrWhiteSpace($flowToken)) {
                throw "BPRT /begin returned no flowToken (state='$beginState')."
            }

            if ($InitialDelaySeconds -gt 0) {
                Wait-DrsDelay -Seconds $InitialDelaySeconds
            }

            $pollUri = "$($cloudCfg.LoginBase)/webapp/bulkaadjtoken/poll?flowToken=$([uri]::EscapeDataString($flowToken))"
            $retryBegin = $false

            for ($i = 0; $i -lt $MaxPollAttempts; $i++) {
                $poll = Invoke-DrsRest -Params @{
                    Method     = 'Get'
                    Uri        = $pollUri
                    Headers    = $headers
                    WebSession = $webSession
                }

                $pollState = if ($poll.PSObject.Properties['state']) { [string]$poll.state } else { '' }
                if ($pollState -in @('Started', 'InProgress', 'Pending', 'Running')) {
                    Write-Verbose "Poll $($i + 1)/${MaxPollAttempts}: state=$pollState"
                    Wait-DrsDelay -Seconds $PollIntervalSeconds
                    continue
                }

                $details = $null
                if ($poll.PSObject.Properties['resultData'] -and $poll.resultData) {
                    $details = if ($poll.resultData -is [string]) { $poll.resultData | ConvertFrom-Json } else { $poll.resultData }
                }

                if ($details -and $details.PSObject.Properties['refresh_token'] -and $details.refresh_token) {
                    break
                }

                $hasErr = ($pollState -like '*Error*') -or
                    ($details -and $details.PSObject.Properties['error'] -and $details.error) -or
                    ($details -and $details.PSObject.Properties['error_description'] -and $details.error_description)

                if ($hasErr) {
                    $errCode = if ($details -and $details.PSObject.Properties['error']) { [string]$details.error } else { '' }
                    $errDesc = if ($details -and $details.PSObject.Properties['error_description']) { [string]$details.error_description } else { "state=$pollState" }
                    $lastInfo = Get-BulkTokenErrorInfo -ErrorCode $errCode -ErrorDescription $errDesc
                    [void]$errorHistory.Add("Attempt $attempt /poll #$($i + 1): error=$($lastInfo.ErrorCode) desc=$($lastInfo.ErrorDescription)")

                    if ($lastInfo.IsRetryable -and $attempt -lt $totalAttempts) {
                        Write-Warning "Attempt $attempt/$totalAttempts /poll failed ($($lastInfo.ErrorCode)): $($lastInfo.ErrorDescription). Retrying with a new /begin..."
                        $retryBegin = $true
                    }
                    break
                }

                Wait-DrsDelay -Seconds $PollIntervalSeconds
            }

            if ($details -and $details.PSObject.Properties['refresh_token'] -and $details.refresh_token) {
                break
            }
            if (-not $retryBegin) {
                break
            }
        }

        if (-not ($details -and $details.PSObject.Properties['refresh_token'] -and $details.refresh_token)) {
            $errCode = if ($lastInfo) { $lastInfo.ErrorCode } else { 'timeout' }
            $errDesc = if ($lastInfo) { $lastInfo.ErrorDescription } else { 'Polling timed out without returning a refresh_token.' }
            $lines = @(
                "Failed to create BPRT after $attemptsMade attempt(s) (PackageId=$currentPid). error=$errCode desc=$errDesc"
                "Caller: $callerSummary"
            )
            if ($errorHistory.Count -gt 1) {
                $lines += ''
                $lines += 'Error History:'
                foreach ($entry in $errorHistory) { $lines += "  - $entry" }
            }
            if ($lastInfo -and $lastInfo.Hints.Count -gt 0) {
                $lines += ''
                $lines += $lastInfo.Hints
            }
            throw ($lines -join [Environment]::NewLine)
        }

        $upn = "package_$currentPid"
        if ($details.PSObject.Properties['id_token'] -and $details.id_token) {
            try {
                $idClaims = ConvertFrom-JwtPayload -Jwt ([string]$details.id_token)
                if ($idClaims.PSObject.Properties['upn'] -and $idClaims.upn) {
                    $upn = [string]$idClaims.upn
                }
            }
            catch {
                Write-Verbose "Could not decode id_token UPN claim: $($_.Exception.Message)"
            }
        }

        $savedTo = $null
        if (-not [string]::IsNullOrWhiteSpace($OutputPath)) {
            if (-not (Test-Path -LiteralPath $OutputPath)) {
                New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null
            }
            $savedTo = Join-Path -Path $OutputPath -ChildPath "$upn-BPRT.json"
            $details | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $savedTo -Encoding utf8
        }

        [pscustomobject]@{
            PSTypeName  = 'EntraBPRT.BulkToken'
            BPRT        = [string]$details.refresh_token
            Username    = $upn
            PackageId   = $currentPid
            TenantId    = $tenantId
            ExpiresUtc  = $resolvedExpiry.ExpiresUtc
            SavedTo     = $savedTo
            RawResponse = $details
        }
    }
}
