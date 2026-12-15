<#
.SYNOPSIS
    subx - extract a soft text subtitle from a remote MKV (thin wrapper around subx.py)

.DESCRIPTION
    Downloads only the Matroska index (SeekHead/Cues) plus one small HTTP Range
    request per subtitle block, then rebuilds a .srt. The video is never fetched.
    Needs Python 3 (py launcher or python on PATH) and a server that supports
    Range requests.

.PARAMETER Url
    Direct http(s) link to the .mkv file.

.PARAMETER Output
    Output .srt path, or '-' for stdout. Defaults to <video name>.srt.

.PARAMETER Track
    Force a subtitle TrackNumber (list them first with -List).

.PARAMETER List
    List soft text subtitle tracks and exit.

.PARAMETER Check
    Probe the link only: follow the redirect, confirm Range support and print
    the file size. Use this to test whether the VPN/proxy situation is fixed.

.PARAMETER Timeout
    Per-request timeout in seconds (default 30).

.PARAMETER Retries
    Attempts per range request (default 4).

.EXAMPLE
    subx 'https://cdn.example.com/movie.mkv' -List

.EXAMPLE
    subx 'https://cdn.example.com/movie.mkv' -Output .\movie.srt

.EXAMPLE
    subx 'https://cdn.example.com/movie.mkv' -Track 3 -Output .\movie.fa.srt
#>
function subx {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string]$Url,

        [Alias('o')]
        [Parameter(Position = 1)]
        [string]$Output,

        [Alias('t')]
        [int]$Track,

        [Alias('l')]
        [switch]$List,

        [Alias('c')]
        [switch]$Check,

        [double]$Timeout,

        [int]$Retries
    )

    $pyScript = Join-Path $HOME '.config\scripts\subx.py'
    if (-not (Test-Path $pyScript)) {
        $pyScript = Join-Path $HOME '.local\share\chezmoi\dot_config\scripts\subx.py'
    }
    if (-not (Test-Path $pyScript)) {
        throw "subx.py not found (looked in ~/.config/scripts and the chezmoi repo)"
    }

    $python = if (Get-Command py -ErrorAction SilentlyContinue) { @('py', '-3') }
              elseif (Get-Command python -ErrorAction SilentlyContinue) { @('python') }
              else { throw 'Python 3 not found on PATH (install Python or the py launcher)' }

    $cli = @($pyScript, $Url)
    if ($PSBoundParameters.ContainsKey('Output')) { $cli += @('-o', $Output) }
    if ($PSBoundParameters.ContainsKey('Track')) { $cli += @('-t', "$Track") }
    if ($List) { $cli += '--list' }
    if ($Check) { $cli += '--check' }
    if ($PSBoundParameters.ContainsKey('Timeout')) { $cli += @('--timeout', "$Timeout") }
    if ($PSBoundParameters.ContainsKey('Retries')) { $cli += @('--retries', "$Retries") }

    $exe = $python[0]
    $exeArgs = @($python | Select-Object -Skip 1) + $cli
    & $exe @exeArgs
}
