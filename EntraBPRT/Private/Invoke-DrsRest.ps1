# SPDX-License-Identifier: AGPL-3.0-or-later

function Invoke-DrsRest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable]$Params
    )

    if ($null -ne $script:RestInvoker) {
        return (& $script:RestInvoker $Params)
    }

    return Invoke-RestMethod @Params
}

function Wait-DrsDelay {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [int]$Seconds
    )

    if ($Seconds -le 0) { return }

    if ($null -ne $script:SleepHandler) {
        & $script:SleepHandler $Seconds
        return
    }

    Start-Sleep -Seconds $Seconds
}
