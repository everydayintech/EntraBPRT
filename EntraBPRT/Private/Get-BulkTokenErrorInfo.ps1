# SPDX-License-Identifier: AGPL-3.0-or-later

function Get-BulkTokenErrorInfo {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [string]$ErrorCode,
        [string]$ErrorDescription
    )

    $desc = if ($ErrorDescription) { $ErrorDescription } else { '' }
    $code = if ($ErrorCode) { $ErrorCode } else { '' }

    $codes = @([regex]::Matches($desc, 'AADSTS\d+') | ForEach-Object { $_.Value } | Select-Object -Unique)
    $isKeyNotFound = ($codes -contains 'AADSTS135010') -or ($desc -like "*UserPrincipal doesn't have the key ID configured*")
    $isTransient = ($codes -contains 'AADSTS90202') -or ($desc -like '*transient error*')

    $terminalCodes = @(
        'AADSTS650051', 'AADSTS650052', 'AADSTS650053', 'AADSTS650054', 'AADSTS650056', 'AADSTS650057',
        'AADSTS90092', 'AADSTS901142',
        'AADSTS240001', 'AADSTS240005',
        'AADSTS50076', 'AADSTS50079', 'AADSTS53003', 'AADSTS50158',
        'AADSTS700016', 'AADSTS7000215'
    )
    $hasTerminal = @($codes | Where-Object { $terminalCodes -contains $_ }).Count -gt 0

    $isRetryable = (-not $hasTerminal) -and (
        $isTransient -or
        $isKeyNotFound -or
        ($code -eq 'unauthorized_client' -and $codes.Count -eq 0)
    )

    $hints = @()
    if ($isKeyNotFound) {
        $hints += 'AADSTS135010 (KeyNotFound) — Entra ID rejected the internal /authorize call for package_<pid>:'
        $hints += '  1. Avoid FIDO2/Passkey/TAP authentication (amr containing fido/ngcmfa/tap triggers AADSTS135010 even if pwd is also present). Use a cloud-native password account (ROPC or password + non-FIDO MFA).'
        $hints += '  2. In Entra admin center -> Devices -> Device settings: include the caller and your bulk enrollment group in "Users may join devices to Microsoft Entra" (or set to All), and set "Require MFA to register or join devices" to No for ROPC automation.'
        $hints += '  3. Ensure the AADJ CSP service principal (b90d5b8f-5503-4153-b545-b31cecfaece2) exists in Enterprise Applications.'
        $hints += '  4. Ensure the account holds Global Administrator, Cloud Device Administrator, Intune Administrator, or Windows 365 Administrator.'
    }
    elseif ($codes -contains 'AADSTS901142') {
        $hints += "AADSTS901142 — Requested bulk token lifetime exceeds Entra ID's $($script:MaxBulkTokenDays)-day UTC ceiling. Use ([DateTime]::UtcNow.Date.AddDays($($script:MaxBulkTokenDays))) or shorter."
    }
    elseif ($codes -contains 'AADSTS90202') {
        $hints += 'AADSTS90202 — Transient backend error or PackageId reuse collision (Entra ID rejects reusing an existing PackageId). Omit -PackageId so a fresh GUID is generated.'
    }
    elseif ($codes -contains 'AADSTS650051') {
        $hints += 'AADSTS650051 — Application consent or service principal conflict. Verify AADJ CSP (b90d5b8f-5503-4153-b545-b31cecfaece2) and Microsoft.Azure.SyncFabric (00000014-0000-0000-c000-000000000000) exist and are enabled.'
    }
    elseif ($codes -contains 'AADSTS90092') {
        $hints += 'AADSTS90092 — Missing Microsoft.Azure.SyncFabric service principal (00000014-0000-0000-c000-000000000000). Provision it with New-MgServicePrincipal -AppId "00000014-0000-0000-c000-000000000000".'
    }
    elseif (($codes -contains 'AADSTS240001') -or ($codes -contains 'AADSTS240005')) {
        $hints += 'Caller lacks required role (Global/Cloud Device/Intune Admin) or is excluded from "Users may join devices to Microsoft Entra".'
    }
    elseif (($codes -contains 'AADSTS50079') -or ($codes -contains 'AADSTS53003')) {
        $hints += 'MFA or Conditional Access blocked the request. For ROPC automation, set Device Registration Policy multiFactorAuthConfiguration to notRequired and exclude the dedicated BPRT service account from MFA CA policies.'
    }

    [pscustomobject]@{
        ErrorCode        = $code
        AadstsCodes      = $codes
        IsKeyNotFound    = $isKeyNotFound
        IsRetryable      = $isRetryable
        IsTerminal       = $hasTerminal
        ErrorDescription = $desc
        Hints            = $hints
    }
}
