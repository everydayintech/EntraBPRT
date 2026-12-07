# SPDX-License-Identifier: AGPL-3.0-or-later

function ConvertFrom-JwtPayload {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [string]$Jwt
    )

    $parts = $Jwt.Split('.')
    if ($parts.Length -lt 2) {
        throw 'Invalid JWT format: expected at least two dot-separated segments.'
    }

    $padded = $parts[1].Replace('-', '+').Replace('_', '/')
    switch ($padded.Length % 4) {
        2 { $padded += '==' }
        3 { $padded += '=' }
        0 { }
        default { throw 'Invalid base64url payload length in JWT.' }
    }

    $bytes = [System.Convert]::FromBase64String($padded)
    return ([System.Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json)
}
