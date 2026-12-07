# SPDX-License-Identifier: AGPL-3.0-or-later

function Resolve-ExpiryDate {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [datetime]$Expires,

        [Parameter()]
        [datetime]$UtcNow = [DateTime]::UtcNow,

        [Parameter()]
        [switch]$ClampToMax
    )

    $utcNowDate = $UtcNow.ToUniversalTime().Date
    $maxDate = $utcNowDate.AddDays($script:MaxBulkTokenDays)
    $targetDate = if ($Expires.Kind -eq [DateTimeKind]::Utc) {
        $Expires.Date
    }
    else {
        $Expires.Date
    }

    if ($targetDate -le $utcNowDate) {
        throw "Expiration date ($($targetDate.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture))) must be after today's UTC date ($($utcNowDate.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)))."
    }

    if ($targetDate -gt $maxDate) {
        if ($ClampToMax) {
            Write-Warning "Expiration date capped at Entra ID maximum of $($script:MaxBulkTokenDays) days from UTC date ($($maxDate.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)))."
            $targetDate = $maxDate
        }
        else {
            throw "Expiration date ($($targetDate.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture))) exceeds the Entra ID maximum of $($script:MaxBulkTokenDays) days from UTC date ($($maxDate.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)); longer lifetimes fail with AADSTS901142)."
        }
    }

    [pscustomobject]@{
        ExpiresUtc = [DateTime]::SpecifyKind($targetDate, [DateTimeKind]::Utc)
        Formatted  = $targetDate.ToString('MM/dd/yyyy', [cultureinfo]::InvariantCulture)
    }
}
