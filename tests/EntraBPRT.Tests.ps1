# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 J. Ammann & A. Tuor

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Path $PSScriptRoot -Parent
$moduleManifest = Join-Path -Path $repoRoot -ChildPath 'EntraBPRT/EntraBPRT.psd1'

$script:Passed = 0
$script:Failed = 0
$script:Failures = [System.Collections.ArrayList]::new()

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "Assertion failed: $Message" }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    if ($Expected -ne $Actual) {
        throw "Assertion failed ($Message): expected '$Expected', got '$Actual'."
    }
}

function New-FakeJwt {
    param([hashtable]$Payload)
    $headerB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"alg":"RS256","typ":"JWT"}')).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    $json = $Payload | ConvertTo-Json -Compress
    $payloadB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    "$headerB64.$payloadB64.fakesig"
}

function New-ValidDrsJwt {
    param(
        [string[]]$Amr = @('pwd'),
        [string]$Upn = 'svc-bprt@contoso.onmicrosoft.com',
        [string]$Aud = 'urn:ms-drs:enterpriseregistration.windows.net',
        [long]$ExpOffsetSeconds = 3600
    )
    $payload = @{
        aud   = $Aud
        tid   = '2fbe9794-e7c6-4289-a08c-81efc9e244cc'
        appid = '1b730954-1685-4b74-9bfd-dac224a7b894'
        exp   = [DateTimeOffset]::UtcNow.AddSeconds($ExpOffsetSeconds).ToUnixTimeSeconds()
        amr   = $Amr
    }
    if ($Upn) { $payload['upn'] = $Upn }
    New-FakeJwt -Payload $payload
}

function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
        $script:Passed++
        Write-Host "  [PASS] $Name" -ForegroundColor Green
    }
    catch {
        $script:Failed++
        [void]$script:Failures.Add("$Name :: $($_.Exception.Message)")
        Write-Host "  [FAIL] $Name :: $($_.Exception.Message)" -ForegroundColor Red
    }
    finally {
        $mod = Get-Module -Name EntraBPRT
        if ($mod) {
            & $mod {
                $script:RestInvoker = $null
                $script:SleepHandler = $null
            }
        }
    }
}

function Set-ModuleMocks {
    param(
        [scriptblock]$RestInvoker,
        [scriptblock]$SleepHandler = { param($Seconds) }
    )
    $mod = Get-Module -Name EntraBPRT -ErrorAction Stop
    & $mod {
        param($r, $s)
        $script:RestInvoker = $r
        $script:SleepHandler = $s
    } $RestInvoker $SleepHandler
}

Write-Host "`nRunning EntraBPRT Test Suite..." -ForegroundColor Cyan

# ==============================================================================
# 1. Manifest, Syntax, Help & Template Validation
# ==============================================================================

Test-Case 'Test-ModuleManifest succeeds and FileList entries exist' {
    $info = Test-ModuleManifest -Path $moduleManifest -ErrorAction Stop
    Assert-Equal 'J. Ammann & A. Tuor' $info.Author 'Author'
    Assert-Equal '5.1' $info.PowerShellVersion.ToString() 'PowerShellVersion'
    Assert-Equal 'https://www.gnu.org/licenses/agpl-3.0.en.html' $info.LicenseUri.ToString() 'LicenseUri'
    Assert-Equal 5 $info.ExportedFunctions.Count 'ExportedFunctions count'
    foreach ($rel in $info.FileList) {
        Assert-True (Test-Path -LiteralPath $rel) "FileList path exists: $rel"
    }
}

Test-Case 'Import-Module exports exact 5 public cmdlets and leaks zero private helpers' {
    Import-Module -Name $moduleManifest -Force -ErrorAction Stop
    $exported = @((Get-Command -Module EntraBPRT).Name | Sort-Object)
    $expected = @(
        'Get-EntraDrsToken'
        'Get-EntraKeyVaultSecret'
        'New-EntraBulkToken'
        'Set-EntraKeyVaultSecret'
        'Sync-EntraBulkTokenToKeyVault'
    )
    Assert-Equal ($expected -join ',') ($exported -join ',') 'Exported function list'
    Assert-True ($null -eq (Get-Command -Name 'Invoke-DrsRest' -ErrorAction SilentlyContinue)) 'Private helper not exported'
    Assert-True ($null -eq (Get-Command -Name 'Get-ManagedIdentityToken' -ErrorAction SilentlyContinue)) 'MI helper not exported'
}

Test-Case 'All PowerShell files parse with zero AST syntax errors' {
    $psFiles = Get-ChildItem -Path $repoRoot -Recurse -Include '*.ps1', '*.psm1', '*.psd1' -File
    Assert-True ($psFiles.Count -ge 12) 'Expected at least 12 PowerShell files'
    foreach ($f in $psFiles) {
        $tokens = $null
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$errors)
        Assert-Equal 0 $errors.Count "Syntax errors in $($f.Name)"
    }
}

Test-Case 'Get-Help about_EntraBPRT and cmdlet help are populated' {
    $about = Get-Help -Name about_EntraBPRT -ErrorAction Stop | Out-String
    foreach ($needle in @('90', 'AADSTS901142', 'AADSTS135010', 'AADJ CSP', 'AI:W', 'J. Ammann & A. Tuor')) {
        Assert-True ($about -match [regex]::Escape($needle)) "about_EntraBPRT mentions '$needle'"
    }

    foreach ($cmd in @('Get-EntraDrsToken', 'New-EntraBulkToken', 'Get-EntraKeyVaultSecret', 'Set-EntraKeyVaultSecret', 'Sync-EntraBulkTokenToKeyVault')) {
        $h = Get-Help -Name $cmd -ErrorAction Stop
        Assert-True (-not [string]::IsNullOrWhiteSpace($h.Synopsis)) "$cmd has Synopsis"
        Assert-True ($null -ne $h.Examples -and @($h.Examples.Example).Count -ge 1) "$cmd has at least one Example"
    }
}

Test-Case 'ARM JSON, parameters JSON, and Bicep templates validate cleanly' {
    $armPath = Join-Path -Path $repoRoot -ChildPath 'deploy/azuredeploy.json'
    $paramPath = Join-Path -Path $repoRoot -ChildPath 'deploy/azuredeploy.parameters.json'
    $bicepPath = Join-Path -Path $repoRoot -ChildPath 'deploy/main.bicep'
    $rbacBicepPath = Join-Path -Path $repoRoot -ChildPath 'deploy/modules/keyvault-rbac.bicep'

    $arm = Get-Content -LiteralPath $armPath -Raw | ConvertFrom-Json
    $armParams = Get-Content -LiteralPath $paramPath -Raw | ConvertFrom-Json
    $bicepText = Get-Content -LiteralPath $bicepPath -Raw
    $rbacText = Get-Content -LiteralPath $rbacBicepPath -Raw

    Assert-True ($null -ne $arm.parameters.useExistingKeyVault) 'ARM has useExistingKeyVault param'
    Assert-True ($null -ne $arm.parameters.existingKeyVaultResourceGroup) 'ARM has existingKeyVaultResourceGroup param'
    Assert-True ($null -ne $armParams.parameters.useExistingKeyVault) 'Parameters file has useExistingKeyVault'
    Assert-True (($arm.resources | Where-Object { $_.type -eq 'Microsoft.KeyVault/vaults' }).condition -eq "[not(parameters('useExistingKeyVault'))]") 'Key Vault creation is conditional'
    Assert-True (($arm.resources | Where-Object { $_.type -eq 'Microsoft.Automation/automationAccounts' }).identity.type -eq 'SystemAssigned') 'Automation Account has SystemAssigned MI'
    Assert-Equal 'b86a8fe4-44ce-4948-aee5-eccb2c155cd7' $arm.variables.keyVaultSecretsOfficerRoleId 'Key Vault Secrets Officer GUID'
    Assert-True ($bicepText -match 'param useExistingKeyVault bool = false') 'Bicep has useExistingKeyVault'
    Assert-True ($rbacText -match 'b86a8fe4-44ce-4948-aee5-eccb2c155cd7') 'RBAC Bicep module has Key Vault Secrets Officer role'
}

# ==============================================================================
# 2. Get-EntraDrsToken Tests
# ==============================================================================

Test-Case 'Get-EntraDrsToken ROPC sends expected form payload and returns access_token' {
    $ctx = @{ Calls = [System.Collections.ArrayList]::new() }
    $fakeJwt = New-ValidDrsJwt
    Set-ModuleMocks -RestInvoker {
        param($p)
        [void]$ctx.Calls.Add($p)
        [pscustomobject]@{ access_token = $fakeJwt; expires_in = 3599 }
    }

    $cred = [pscredential]::new('svc-bprt@contoso.onmicrosoft.com', (ConvertTo-SecureString 'S3cret!' -AsPlainText -Force))
    $tok = Get-EntraDrsToken -Tenant 'contoso.onmicrosoft.com' -Credential $cred

    Assert-Equal $fakeJwt $tok 'Returned JWT'
    Assert-Equal 1 $ctx.Calls.Count 'Single token call'
    Assert-Equal 'https://login.microsoftonline.com/contoso.onmicrosoft.com/oauth2/token' $ctx.Calls[0].Uri 'Token URI'
    Assert-Equal 'password' $ctx.Calls[0].Body.grant_type 'grant_type'
    Assert-Equal 'urn:ms-drs:enterpriseregistration.windows.net' $ctx.Calls[0].Body.resource 'DRS resource'
}

Test-Case 'Get-EntraDrsToken ROPC adds actionable hint on AADSTS50079' {
    Set-ModuleMocks -RestInvoker {
        param($p)
        throw '{"error":"interaction_required","error_description":"AADSTS50079: Due to a configuration change made by your administrator, you must use multi-factor authentication."}'
    }
    $cred = [pscredential]::new('svc-bprt@contoso.onmicrosoft.com', (ConvertTo-SecureString 'S3cret!' -AsPlainText -Force))
    $threw = $false
    try {
        [void](Get-EntraDrsToken -Tenant 'contoso.onmicrosoft.com' -Credential $cred)
    }
    catch {
        $threw = $true
        Assert-True ($_.Exception.Message -match 'multiFactorAuthConfiguration') 'Hint mentions multiFactorAuthConfiguration'
    }
    Assert-True $threw 'Expected ROPC to throw on AADSTS50079'
}

Test-Case 'Get-EntraDrsToken DeviceCode handles authorization_pending and slow_down' {
    $ctx = @{ TokenAttempt = 0; Sleeps = [System.Collections.ArrayList]::new() }
    $fakeJwt = New-ValidDrsJwt
    Set-ModuleMocks -RestInvoker {
        param($p)
        if ($p.Uri -like '*devicecode*') {
            return [pscustomobject]@{
                device_code      = 'dev-123'
                user_code        = 'ABCD-1234'
                verification_url = 'https://microsoft.com/devicelogin'
                message          = 'Sign in test'
                interval         = 1
                expires_in       = 60
            }
        }
        $ctx.TokenAttempt++
        if ($ctx.TokenAttempt -eq 1) { throw '{"error":"authorization_pending"}' }
        if ($ctx.TokenAttempt -eq 2) { throw '{"error":"slow_down"}' }
        return [pscustomobject]@{ access_token = $fakeJwt }
    } -SleepHandler {
        param($Seconds)
        [void]$ctx.Sleeps.Add($Seconds)
    }

    $tok = Get-EntraDrsToken -Tenant 'contoso.onmicrosoft.com' -UseDeviceCode
    Assert-Equal $fakeJwt $tok 'DeviceCode returned token'
    Assert-Equal 3 $ctx.TokenAttempt 'Polled 3 times'
    Assert-Equal 6 $ctx.Sleeps[2] 'slow_down increased interval by +5s'
}

# ==============================================================================
# 3. New-EntraBulkToken Tests
# ==============================================================================

Test-Case 'New-EntraBulkToken pipeline, 90d UTC default, WebSession affinity, URL-encoded flowToken, Started->InProgress->Success' {
    $ctx = @{ BeginSession = $null; PollSessions = [System.Collections.ArrayList]::new(); PollUris = [System.Collections.ArrayList]::new(); PollCount = 0; BeginBody = $null }
    $drsJwt = New-ValidDrsJwt
    $pkgGuid = [guid]::NewGuid()
    $idJwt = New-FakeJwt -Payload @{ upn = "package_$pkgGuid@contoso.onmicrosoft.com" }

    Set-ModuleMocks -RestInvoker {
        param($p)
        if ($p.Uri -like '*/begin') {
            $ctx.BeginSession = $p.WebSession
            $ctx.BeginBody = $p.Body | ConvertFrom-Json
            return [pscustomobject]@{ state = 'Started'; flowToken = 'abc+def/ghi==' }
        }
        $ctx.PollCount++
        [void]$ctx.PollSessions.Add($p.WebSession)
        [void]$ctx.PollUris.Add($p.Uri)
        if ($ctx.PollCount -eq 1) { return [pscustomobject]@{ state = 'Started' } }
        if ($ctx.PollCount -eq 2) { return [pscustomobject]@{ state = 'InProgress' } }
        return [pscustomobject]@{
            state      = 'CompleteSuccess'
            resultData = ([pscustomobject]@{ refresh_token = 'BPRT-TOKEN-VALUE'; id_token = $idJwt } | ConvertTo-Json -Compress)
        }
    }

    $res = $drsJwt | New-EntraBulkToken -Name 'Autopilot-Prod' -PackageId $pkgGuid -InitialDelaySeconds 0 -PollIntervalSeconds 1

    Assert-Equal 'BPRT-TOKEN-VALUE' $res.BPRT 'BPRT extracted'
    Assert-Equal "package_$pkgGuid@contoso.onmicrosoft.com" $res.Username 'UPN decoded from id_token'
    Assert-Equal ([DateTime]::UtcNow.Date.AddDays(90)) $res.ExpiresUtc 'Default expiry is UTC+90d'
    Assert-True ($null -ne $ctx.BeginSession) 'Begin used WebSession'
    Assert-True ([object]::ReferenceEquals($ctx.BeginSession, $ctx.PollSessions[0])) 'Same WebSession preserved across /begin -> /poll'
    Assert-True ($ctx.PollUris[0] -match 'flowToken=abc%2Bdef%2Fghi%3D%3D') 'flowToken URL-encoded'
}

Test-Case 'New-EntraBulkToken clamps >90d with warning and throws with -StrictExpiry' {
    $drsJwt = New-ValidDrsJwt
    $ctx = @{ BeginExp = $null }
    Set-ModuleMocks -RestInvoker {
        param($p)
        if ($p.Uri -like '*/begin') {
            $ctx.BeginExp = ($p.Body | ConvertFrom-Json).exp
            return [pscustomobject]@{ state = 'Started'; flowToken = 'ft1' }
        }
        return [pscustomobject]@{
            state      = 'CompleteSuccess'
            resultData = '{"refresh_token":"TOK-90"}'
        }
    }

    $tooLong = [DateTime]::UtcNow.Date.AddDays(180)
    $warn = $null
    $res = New-EntraBulkToken -AccessToken $drsJwt -Expires $tooLong -InitialDelaySeconds 0 -WarningVariable warn -WarningAction SilentlyContinue
    Assert-Equal ([DateTime]::UtcNow.Date.AddDays(90)) $res.ExpiresUtc 'Clamped to UTC+90d'
    Assert-True (@($warn).Count -ge 1) 'Clamping emitted a warning'

    $threw = $false
    try {
        [void](New-EntraBulkToken -AccessToken $drsJwt -Expires $tooLong -StrictExpiry -InitialDelaySeconds 0)
    }
    catch {
        $threw = $true
        Assert-True ($_.Exception.Message -match 'AADSTS901142') 'StrictExpiry error mentions AADSTS901142'
    }
    Assert-True $threw 'StrictExpiry throws when >90d'
}

Test-Case 'New-EntraBulkToken generates fresh PackageId on retry and fails fast on terminal AADSTS650051' {
    $drsJwt = New-ValidDrsJwt
    $ctx = @{ BeginPids = [System.Collections.ArrayList]::new(); Attempt = 0 }
    Set-ModuleMocks -RestInvoker {
        param($p)
        if ($p.Uri -like '*/begin') {
            $ctx.Attempt++
            [void]$ctx.BeginPids.Add(($p.Body | ConvertFrom-Json).pid)
            return [pscustomobject]@{ state = 'Started'; flowToken = "ft-$($ctx.Attempt)" }
        }
        if ($ctx.Attempt -eq 1) {
            return [pscustomobject]@{
                state      = 'CompleteError'
                resultData = '{"error":"invalid_grant","error_description":"AADSTS240004: transient error during authorize"}'
            }
        }
        return [pscustomobject]@{
            state      = 'CompleteSuccess'
            resultData = '{"refresh_token":"TOK-RETRY-OK"}'
        }
    }

    $res = New-EntraBulkToken -AccessToken $drsJwt -MaxRetries 1 -InitialDelaySeconds 0 -WarningAction SilentlyContinue
    Assert-Equal 'TOK-RETRY-OK' $res.BPRT 'Retry succeeded'
    Assert-Equal 2 $ctx.BeginPids.Count 'Made 2 /begin attempts'
    Assert-True ($ctx.BeginPids[0] -ne $ctx.BeginPids[1]) 'Fresh PackageId generated on retry'

    # Now test fail-fast on terminal AADSTS650051
    $ctx2 = @{ BeginCalls = 0 }
    Set-ModuleMocks -RestInvoker {
        param($p)
        if ($p.Uri -like '*/begin') {
            $ctx2.BeginCalls++
            return [pscustomobject]@{ state = 'Started'; flowToken = 'ft-term' }
        }
        return [pscustomobject]@{
            state      = 'CompleteError'
            resultData = '{"error":"unauthorized_client","error_description":"AADSTS650051: Application b90d5b8f-5503-4153-b545-b31cecfaece2 missing"}'
        }
    }

    $threw = $false
    try {
        [void](New-EntraBulkToken -AccessToken $drsJwt -MaxRetries 3 -InitialDelaySeconds 0)
    }
    catch {
        $threw = $true
        Assert-True ($_.Exception.Message -match 'AADSTS650051') 'Error mentions AADSTS650051'
        Assert-True ($_.Exception.Message -match 'upn=svc-bprt@contoso\.onmicrosoft\.com') 'Single-element amr=[pwd] JWT decoded caller UPN cleanly under StrictMode'
    }
    Assert-True $threw 'Terminal error threw'
    Assert-Equal 1 $ctx2.BeginCalls 'Terminal AADSTS650051 did not retry'
}

Test-Case 'New-EntraBulkToken warns on FIDO2 amr, validates audience, supports -OutputPath and -WhatIf' {
    $fidoJwt = New-ValidDrsJwt -Amr @('pwd', 'fido', 'mfa')
    $tmpDir = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ("entrabprt-test-" + [guid]::NewGuid().ToString('N'))
    try {
        Set-ModuleMocks -RestInvoker {
            param($p)
            if ($p.Uri -like '*/begin') { return [pscustomobject]@{ state = 'Started'; flowToken = 'ft' } }
            return [pscustomobject]@{ state = 'CompleteSuccess'; resultData = '{"refresh_token":"TOK-FILE"}' }
        }

        $warn = $null
        $res = New-EntraBulkToken -AccessToken $fidoJwt -OutputPath $tmpDir -InitialDelaySeconds 0 -WarningVariable warn -WarningAction SilentlyContinue
        Assert-True (($warn -join ' ') -match 'AADSTS135010') 'FIDO2 warning emitted'
        Assert-True (Test-Path -LiteralPath $res.SavedTo) 'OutputPath file created'

        # -WhatIf makes zero REST calls
        $ctxWhatIf = @{ Calls = 0 }
        Set-ModuleMocks -RestInvoker { param($p) $ctxWhatIf.Calls++ }
        $wi = New-EntraBulkToken -AccessToken (New-ValidDrsJwt) -WhatIf
        Assert-True ($null -eq $wi) 'WhatIf returned null'
        Assert-Equal 0 $ctxWhatIf.Calls 'WhatIf made zero HTTP calls'

        # Wrong audience throws without -Force
        $badAudJwt = New-ValidDrsJwt -Aud 'https://graph.microsoft.com'
        $threw = $false
        try { [void](New-EntraBulkToken -AccessToken $badAudJwt) } catch { $threw = $true }
        Assert-True $threw 'Wrong audience rejected'
    }
    finally {
        if (Test-Path -LiteralPath $tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force }
    }
}

# ==============================================================================
# 4. Key Vault & Managed Identity Tests
# ==============================================================================

Test-Case 'Get-EntraKeyVaultSecret uses Azure Automation IDENTITY_ENDPOINT, handles AllowNotFound and USGov' {
    $origEp = $env:IDENTITY_ENDPOINT
    $origHdr = $env:IDENTITY_HEADER
    try {
        $env:IDENTITY_ENDPOINT = 'http://127.0.0.1:42956/MSI/token'
        $env:IDENTITY_HEADER = 'secret-mi-header'
        $ctx = @{ MiReq = $null; KvReq = $null }

        Set-ModuleMocks -RestInvoker {
            param($p)
            if ($p.Uri -like 'http://127.0.0.1:42956*') {
                $ctx.MiReq = $p
                return [pscustomobject]@{ access_token = 'mi-kv-token' }
            }
            $ctx.KvReq = $p
            return [pscustomobject]@{
                value       = 'my-secret'
                id          = 'https://kv-gov.vault.usgovcloudapi.net/secrets/test/v1'
                contentType = 'text/plain'
                attributes  = [pscustomobject]@{ enabled = $true; exp = [DateTimeOffset]::UtcNow.AddDays(30).ToUnixTimeSeconds() }
                tags        = [pscustomobject]@{ ManagedBy = 'EntraBPRT' }
            }
        }

        $sec = Get-EntraKeyVaultSecret -VaultName 'kv-gov' -SecretName 'test' -ManagedIdentityClientId '11111111-1111-1111-1111-111111111111' -Cloud USGov
        Assert-Equal 'my-secret' $sec.Value 'Secret value'
        Assert-Equal 'secret-mi-header' $ctx.MiReq.Headers['X-IDENTITY-HEADER'] 'IDENTITY_HEADER sent'
        Assert-True ($ctx.MiReq.Uri -match 'resource=https%3A%2F%2Fvault\.usgovcloudapi\.net') 'USGov MI resource requested'
        Assert-True ($ctx.MiReq.Uri -match 'client_id=11111111-1111-1111-1111-111111111111') 'User-assigned client_id passed'
        Assert-Equal 'https://kv-gov.vault.usgovcloudapi.net/secrets/test?api-version=7.4' $ctx.KvReq.Uri 'USGov KV URI'

        # AllowNotFound on 404
        Set-ModuleMocks -RestInvoker {
            param($p)
            if ($p.Uri -like 'http://127.0.0.1:42956*') { return [pscustomobject]@{ access_token = 'mi-kv-token' } }
            throw 'SecretNotFound (404)'
        }
        $missing = Get-EntraKeyVaultSecret -VaultName 'kv-gov' -SecretName 'nope' -AllowNotFound
        Assert-True ($null -eq $missing) 'AllowNotFound returns null on 404'
    }
    finally {
        $env:IDENTITY_ENDPOINT = $origEp
        $env:IDENTITY_HEADER = $origHdr
    }
}

Test-Case 'Set-EntraKeyVaultSecret falls back to IMDS and writes exp + tags' {
    $origEp = $env:IDENTITY_ENDPOINT
    $origHdr = $env:IDENTITY_HEADER
    try {
        $env:IDENTITY_ENDPOINT = $null
        $env:IDENTITY_HEADER = $null
        $ctx = @{ ImdsReq = $null; PutReq = $null }

        Set-ModuleMocks -RestInvoker {
            param($p)
            if ($p.Uri -like 'http://169.254.169.254*') {
                $ctx.ImdsReq = $p
                return [pscustomobject]@{ access_token = 'imds-token' }
            }
            $ctx.PutReq = $p
            return [pscustomobject]@{ id = 'https://kv-prod.vault.azure.net/secrets/entra-bprt/v2' }
        }

        $exp = [DateTime]::UtcNow.Date.AddDays(90)
        $res = Set-EntraKeyVaultSecret -VaultName 'kv-prod' -SecretName 'entra-bprt' -SecretValue 'BPRT-SECRET' -ExpiresUtc $exp -Tags @{ ManagedBy = 'EntraBPRT' }

        Assert-Equal 'true' $ctx.ImdsReq.Headers['Metadata'] 'IMDS Metadata header sent'
        Assert-Equal 'Put' $ctx.PutReq.Method 'PUT method'
        $putBody = $ctx.PutReq.Body | ConvertFrom-Json
        Assert-Equal 'BPRT-SECRET' $putBody.value 'PUT value'
        Assert-True ($putBody.attributes.exp -gt 0) 'PUT attributes.exp set'
        Assert-Equal 'EntraBPRT' $putBody.tags.ManagedBy 'PUT tags set'
        Assert-Equal 'https://kv-prod.vault.azure.net/secrets/entra-bprt/v2' $res.Id 'Returned secret id'
    }
    finally {
        $env:IDENTITY_ENDPOINT = $origEp
        $env:IDENTITY_HEADER = $origHdr
    }
}

# ==============================================================================
# 5. Sync-EntraBulkTokenToKeyVault Tests
# ==============================================================================

Test-Case 'Sync-EntraBulkTokenToKeyVault skips rotation when > RenewBeforeDays remain' {
    $ctx = @{ DrsCalls = 0 }
    Set-ModuleMocks -RestInvoker {
        param($p)
        if ($p.Uri -like '*kv-prod.vault.azure.net/secrets/entra-bprt*') {
            return [pscustomobject]@{
                value      = 'EXISTING-BPRT'
                id         = 'https://kv-prod.vault.azure.net/secrets/entra-bprt/v1'
                attributes = [pscustomobject]@{
                    enabled = $true
                    exp     = [DateTimeOffset]::UtcNow.AddDays(50).ToUnixTimeSeconds()
                }
                tags       = [pscustomobject]@{
                    PackageUsername = 'package_abc@contoso.onmicrosoft.com'
                    PackageId       = '11111111-2222-3333-4444-555555555555'
                }
            }
        }
        $ctx.DrsCalls++
        throw "Unexpected call: $($p.Uri)"
    }

    $res = Sync-EntraBulkTokenToKeyVault -TenantId '2fbe9794-e7c6-4289-a08c-81efc9e244cc' -VaultName 'kv-prod' -KeyVaultAccessToken 'kv-tok' -RenewBeforeDays 14
    Assert-Equal 'Skipped' $res.Status 'Skipped rotation'
    Assert-Equal 0 $ctx.DrsCalls 'Zero DRS calls made'
    Assert-True ($null -eq $res.PSObject.Properties['BPRT']) 'Raw BPRT not exposed on SyncResult'
}

Test-Case 'Sync-EntraBulkTokenToKeyVault rotates when missing, reads JSON secret via MI, writes BPRT without leaking secret' {
    $origEp = $env:IDENTITY_ENDPOINT
    $origHdr = $env:IDENTITY_HEADER
    try {
        $env:IDENTITY_ENDPOINT = 'http://127.0.0.1:42956/MSI/token'
        $env:IDENTITY_HEADER = 'auto-hdr'
        $drsJwt = New-ValidDrsJwt
        $ctx = @{ StoredBody = $null }

        Set-ModuleMocks -RestInvoker {
            param($p)
            if ($p.Uri -like 'http://127.0.0.1:42956*') {
                return [pscustomobject]@{ access_token = 'mi-tok' }
            }
            if ($p.Method -eq 'Get' -and $p.Uri -match '/secrets/entra-bprt\?') {
                throw 'SecretNotFound (404)'
            }
            if ($p.Method -eq 'Get' -and $p.Uri -match '/secrets/entra-bprt-service-account\?') {
                return [pscustomobject]@{
                    value      = '{"username":"svc-bprt@contoso.onmicrosoft.com","password":"StrongPassword!"}'
                    attributes = [pscustomobject]@{ enabled = $true }
                }
            }
            if ($p.Uri -like '*/oauth2/token*') {
                return [pscustomobject]@{ access_token = $drsJwt }
            }
            if ($p.Uri -like '*/webapp/bulkaadjtoken/begin*') {
                return [pscustomobject]@{ state = 'Started'; flowToken = 'ft-sync' }
            }
            if ($p.Uri -like '*/webapp/bulkaadjtoken/poll*') {
                return [pscustomobject]@{
                    state      = 'CompleteSuccess'
                    resultData = '{"refresh_token":"SUPER-SECRET-BPRT-999"}'
                }
            }
            if ($p.Method -eq 'Put' -and $p.Uri -match '/secrets/entra-bprt\?') {
                $ctx.StoredBody = $p.Body | ConvertFrom-Json
                return [pscustomobject]@{ id = 'https://kv-prod.vault.azure.net/secrets/entra-bprt/v9' }
            }
            throw "Unexpected call: $($p.Method) $($p.Uri)"
        }

        $res = Sync-EntraBulkTokenToKeyVault -TenantId '2fbe9794-e7c6-4289-a08c-81efc9e244cc' -VaultName 'kv-prod'

        Assert-Equal 'Rotated' $res.Status 'Rotated status'
        Assert-Equal 'SUPER-SECRET-BPRT-999' $ctx.StoredBody.value 'Stored BPRT in Key Vault'
        Assert-Equal 'application/vnd.ms-entra-bprt' $ctx.StoredBody.contentType 'Stored contentType'
        Assert-Equal 'EntraBPRT' $ctx.StoredBody.tags.ManagedBy 'Stored ManagedBy tag'
        Assert-True (($res | Out-String) -notmatch 'SUPER-SECRET-BPRT-999') 'Raw BPRT never appears in SyncResult output'
    }
    finally {
        $env:IDENTITY_ENDPOINT = $origEp
        $env:IDENTITY_HEADER = $origHdr
    }
}

Test-Case 'Sync-EntraBulkTokenToKeyVault supports SplitCredentialSecrets and -Force' {
    $drsJwt = New-ValidDrsJwt
    $ctx = @{ RopcUser = $null; Stored = $false }

    Set-ModuleMocks -RestInvoker {
        param($p)
        if ($p.Method -eq 'Get' -and $p.Uri -like '*secrets/svc-user?*') {
            return [pscustomobject]@{ value = 'split-svc@contoso.onmicrosoft.com'; attributes = [pscustomobject]@{ enabled = $true } }
        }
        if ($p.Method -eq 'Get' -and $p.Uri -like '*secrets/svc-pass?*') {
            return [pscustomobject]@{ value = 'SplitPass!'; attributes = [pscustomobject]@{ enabled = $true } }
        }
        if ($p.Uri -like '*/oauth2/token*') {
            $ctx.RopcUser = $p.Body.username
            return [pscustomobject]@{ access_token = $drsJwt }
        }
        if ($p.Uri -like '*/begin*') { return [pscustomobject]@{ state = 'Started'; flowToken = 'ft-split' } }
        if ($p.Uri -like '*/poll*') { return [pscustomobject]@{ state = 'CompleteSuccess'; resultData = '{"refresh_token":"TOK-SPLIT"}' } }
        if ($p.Method -eq 'Put') { $ctx.Stored = $true; return [pscustomobject]@{ id = 'https://kv-prod.vault.azure.net/secrets/entra-bprt/v10' } }
        throw "Unexpected call: $($p.Method) $($p.Uri)"
    }

    $res = Sync-EntraBulkTokenToKeyVault `
        -TenantId '2fbe9794-e7c6-4289-a08c-81efc9e244cc' `
        -VaultName 'kv-prod' `
        -UsernameSecretName 'svc-user' `
        -PasswordSecretName 'svc-pass' `
        -KeyVaultAccessToken 'kv-tok' `
        -Force

    Assert-Equal 'Rotated' $res.Status 'Force rotated'
    Assert-Equal 'split-svc@contoso.onmicrosoft.com' $ctx.RopcUser 'Split username used'
    Assert-True $ctx.Stored 'Secret written to KV'
}

Test-Case 'Publish-EntraBPRT.ps1 stamps git commit hash into staged manifest, ZIP, and NUPKG' {
    $publishScript = Join-Path -Path $repoRoot -ChildPath 'scripts/Publish-EntraBPRT.ps1'
    $tmpOut = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ("EntraBPRT_PkgTest_" + [guid]::NewGuid().ToString('N').Substring(0, 8))

    $expectedSha = (& git -C $repoRoot rev-parse --verify HEAD 2>$null | Out-String).Trim()
    Assert-True ($expectedSha -match '^[0-9a-f]{40}$') 'HEAD is a 40-char git SHA'
    $isDirty = @(& git -C $repoRoot status --porcelain 2>$null | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count -gt 0
    $expectedCommit = if ($isDirty) { "$expectedSha-dirty" } else { $expectedSha }

    try {
        $result = & $publishScript -PackageOnly -SkipTests -OutputPath $tmpOut
        Assert-Equal 'Packaged' $result.Status 'PackageOnly status'
        Assert-Equal $expectedCommit $result.CommitHash 'ReleaseResult CommitHash'

        # Source manifest remains untouched
        $srcData = Import-PowerShellDataFile -Path $moduleManifest
        Assert-True (-not $srcData.PrivateData.ContainsKey('CommitHash')) 'Source manifest does not contain CommitHash'

        # Staged manifest carries PrivateData.CommitHash and ReleaseNotes Commit line
        $stagedManifest = Join-Path -Path $result.StagedPath -ChildPath 'EntraBPRT.psd1'
        $stagedInfo = Test-ModuleManifest -Path $stagedManifest -ErrorAction Stop
        Assert-Equal $expectedCommit $stagedInfo.PrivateData.CommitHash 'Staged manifest PrivateData.CommitHash'
        Assert-True ($stagedInfo.PrivateData.PSData.ReleaseNotes -match [regex]::Escape("Commit: $expectedCommit")) 'Staged ReleaseNotes contains Commit line'

        Add-Type -AssemblyName System.IO.Compression.FileSystem

        # Verify ZIP contains stamped manifest
        $zip = [System.IO.Compression.ZipFile]::OpenRead($result.ZipPath)
        try {
            $psdEntry = $zip.Entries | Where-Object { $_.FullName -replace '\\', '/' -eq 'EntraBPRT/EntraBPRT.psd1' } | Select-Object -First 1
            Assert-True ($null -ne $psdEntry) 'ZIP contains EntraBPRT/EntraBPRT.psd1'
            $reader = [System.IO.StreamReader]::new($psdEntry.Open())
            try { $zipPsdContent = $reader.ReadToEnd() } finally { $reader.Dispose() }
            Assert-True ($zipPsdContent -match [regex]::Escape("CommitHash = '$expectedCommit'")) 'ZIP manifest contains CommitHash'
            Assert-True ($zipPsdContent -match [regex]::Escape("Commit: $expectedCommit")) 'ZIP manifest ReleaseNotes contains Commit line'
        }
        finally {
            $zip.Dispose()
        }

        # Verify NUPKG contains stamped manifest and nuspec releaseNotes (when PSResourceGet is available)
        if ($result.NupkgPath -and (Test-Path -LiteralPath $result.NupkgPath)) {
            $nupkg = [System.IO.Compression.ZipFile]::OpenRead($result.NupkgPath)
            try {
                $nupkgPsd = $nupkg.Entries | Where-Object { $_.FullName -replace '\\', '/' -eq 'EntraBPRT.psd1' } | Select-Object -First 1
                Assert-True ($null -ne $nupkgPsd) 'NUPKG contains EntraBPRT.psd1'
                $r1 = [System.IO.StreamReader]::new($nupkgPsd.Open())
                try { $nupkgPsdContent = $r1.ReadToEnd() } finally { $r1.Dispose() }
                Assert-True ($nupkgPsdContent -match [regex]::Escape("CommitHash = '$expectedCommit'")) 'NUPKG manifest contains CommitHash'

                $nuspec = $nupkg.Entries | Where-Object { $_.FullName -like '*.nuspec' } | Select-Object -First 1
                Assert-True ($null -ne $nuspec) 'NUPKG contains .nuspec'
                $r2 = [System.IO.StreamReader]::new($nuspec.Open())
                try { $nuspecContent = $r2.ReadToEnd() } finally { $r2.Dispose() }
                Assert-True ($nuspecContent -match [regex]::Escape("Commit: $expectedCommit")) 'NUPKG .nuspec releaseNotes contains Commit line'
            }
            finally {
                $nupkg.Dispose()
            }
        }
    }
    finally {
        if (Test-Path -LiteralPath $tmpOut) {
            Remove-Item -LiteralPath $tmpOut -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Write-Host "`nSummary: $($script:Passed) passed, $($script:Failed) failed." -ForegroundColor Cyan
if ($script:Failed -gt 0) {
    foreach ($f in $script:Failures) { Write-Host "  FAILURE: $f" -ForegroundColor Red }
    exit 1
}
