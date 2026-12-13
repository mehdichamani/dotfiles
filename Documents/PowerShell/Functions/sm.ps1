<#
.SYNOPSIS
    sm - SSH & Secrets Vault Manager (thin wrapper around sm.py)
.EXAMPLE
    sm sync
.EXAMPLE
    sm push
.EXAMPLE
    sm pull
.EXAMPLE
    sm status
#>
function sm {
    [CmdletBinding()]
    param(
        [Parameter(Position=0, ValueFromRemainingArguments=$true)]
        [string[]]$Rest
    )

    $pyScript = Join-Path $HOME ".config\scripts\sm.py"
    if (-not (Test-Path $pyScript)) {
        $pyScript = Join-Path $HOME ".local\share\chezmoi\dot_config\scripts\sm.py"
    }

    & python $pyScript @Rest
}
