#Requires -Version 5.1
<#
  win-access.ps1

  Temporary remote command access for Windows over the local network.
  Starts a tiny line-based TCP server that executes PowerShell commands for a
  client that presents the shared token. Nothing is installed, no service, no
  OpenSSH, no admin rights required (admin is only used to add a firewall rule).

  Run:
    powershell -NoProfile -ExecutionPolicy Bypass -File .\win-access.ps1

  Options:
    -Port 2222      TCP port (a free one is picked if busy)
    -Token 12345678 shared secret, 8 digits by default
    -Timeout 300    per-command timeout in seconds

  Stop with Ctrl+C. The inbound firewall rule is removed on exit.
#>
[CmdletBinding()]
param(
  [int]$Port = 2222,
  [string]$Token = '',
  [int]$Timeout = 300
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

# ------------------------------------------------------------------ helpers --

function New-Token {
  $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  $b = New-Object byte[] 4
  $rng.GetBytes($b)
  $n = [BitConverter]::ToUInt32($b, 0) % 100000000
  return $n.ToString('00000000')
}

function Test-PortFree {
  param([int]$P)
  $l = $null
  try {
    $l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Any, $P)
    $l.Start()
    return $true
  } catch { return $false }
  finally { if ($l) { try { $l.Stop() } catch { } } }
}

function Get-FreePort {
  param([int]$Start)
  for ($p = $Start; $p -lt ($Start + 50); $p++) {
    if (Test-PortFree $p) { return $p }
  }
  throw "no free TCP port between $Start and $($Start + 49)"
}

function Get-LanAddresses {
  $ips = @()
  try {
    $ips = Get-NetIPConfiguration -ErrorAction Stop |
      Where-Object { $_.NetAdapter.Status -eq 'Up' -and $_.IPv4Address } |
      ForEach-Object { $_.IPv4Address.IPAddress } |
      Where-Object { $_ -notlike '127.*' -and $_ -notlike '169.254.*' }
  } catch { }
  if (-not $ips) {
    try {
      $ips = [System.Net.Dns]::GetHostAddresses([System.Net.Dns]::GetHostName()) |
        Where-Object { $_.AddressFamily -eq 'InterNetwork' } |
        ForEach-Object { $_.IPAddressToString } |
        Where-Object { $_ -notlike '127.*' }
    } catch { }
  }
  return @($ips | Select-Object -Unique)
}

function To-B64 { param([string]$S) [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($S)) }
function From-B64 { param([string]$S) [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($S)) }

# Runs one command in a child PowerShell. The child writes "exitcode\n<base64 utf8>"
# into a temp file, so we never depend on console code pages.
$RunnerScript = @'
$ProgressPreference = 'SilentlyContinue'
$global:LASTEXITCODE = 0
$text = ''
$failed = $false
try {
  $script = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($env:WA_CMD))
  $text = Invoke-Expression $script *>&1 | Out-String -Width 4096
} catch {
  $failed = $true
  $text = ($_ | Out-String)
}
$code = 0
if ($failed) { $code = 1 }
elseif ($LASTEXITCODE) { $code = $LASTEXITCODE }
$b64 = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes("$text"))
[System.IO.File]::WriteAllText($env:WA_OUT, "$code`n$b64", [System.Text.Encoding]::ASCII)
'@

function Invoke-Remote {
  param([string]$Script, [string]$Cwd, [int]$TimeoutSec, [int]$MaxChars)

  $outFile = [System.IO.Path]::GetTempFileName()
  $enc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($RunnerScript))
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName  = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  $psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $enc"
  if ($Cwd -and (Test-Path -LiteralPath $Cwd -PathType Container)) { $psi.WorkingDirectory = $Cwd }
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow  = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError  = $true
  try {
    $psi.EnvironmentVariables['WA_CMD'] = (To-B64 $Script)
    $psi.EnvironmentVariables['WA_OUT'] = $outFile
  } catch { }

  $p = New-Object System.Diagnostics.Process
  $p.StartInfo = $psi
  [void]$p.Start()
  $so = $p.StandardOutput.ReadToEndAsync()
  $se = $p.StandardError.ReadToEndAsync()
  $exitOk = $p.WaitForExit($TimeoutSec * 1000)
  if (-not $exitOk) { try { $p.Kill() } catch { }; try { [void]$p.WaitForExit(5000) } catch { } }

  $code = -1
  $text = ''
  $timedOut = -not $exitOk
  try {
    if (Test-Path -LiteralPath $outFile) {
      $raw = [System.IO.File]::ReadAllText($outFile)
      $nl = $raw.IndexOf("`n")
      if ($nl -gt 0) {
        $code = [int]$raw.Substring(0, $nl).Trim()
        $b64 = $raw.Substring($nl + 1).Trim()
        if ($b64) { $text = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64)) }
      } else {
        $code = 0
      }
    }
  } catch { $text = "win-access: could not read result: $($_.Exception.Message)" }
  finally { try { Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue } catch { } }

  try { if (-not $so.IsCompleted) { [void]$so.Wait(1000) } ; $extra = $so.Result } catch { $extra = '' }
  try { $errText = $se.Result } catch { $errText = '' }
  if ($timedOut) { $text += "`n[win-access] command killed after $TimeoutSec s" }
  if ($extra) { $text += "`n" + $extra }
  if ($errText) { $text += "`n" + $errText }
  if ($text.Length -gt $MaxChars) {
    $text = $text.Substring(0, $MaxChars) + "`n[win-access] output truncated at $MaxChars chars"
  }
  return [pscustomobject]@{ Code = $code; Text = $text; TimedOut = $timedOut }
}

function Send-Chunked {
  param($Writer, [string]$Header, [string]$Text)
  $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
  $size = 6000
  $chunks = New-Object System.Collections.ArrayList
  if ($bytes.Length -eq 0) {
    [void]$chunks.Add('')
  } else {
    for ($i = 0; $i -lt $bytes.Length; $i += $size) {
      $len = [Math]::Min($size, $bytes.Length - $i)
      [void]$chunks.Add([Convert]::ToBase64String($bytes, $i, $len))
    }
  }
  $Writer.WriteLine("$Header $($chunks.Count)")
  foreach ($c in $chunks) { $Writer.WriteLine($c) }
}

# ---------------------------------------------------------------- start up ---

$isAdmin = $false
try {
  $id = [System.Security.Principal.WindowsIdentity]::GetCurrent()
  $isAdmin = (New-Object System.Security.Principal.WindowsPrincipal($id)).IsInRole(
    [System.Security.Principal.WindowsBuiltInRole]::Administrator)
} catch { }

if (-not $Token) { $Token = New-Token }
if (-not (Test-PortFree $Port)) { $Port = Get-FreePort $Port }

$RuleName = "win-access-temp-$Port"
$ruleAdded = $false
if ($isAdmin) {
  try {
    if (-not (Get-NetFirewallRule -DisplayName $RuleName -ErrorAction SilentlyContinue)) {
      New-NetFirewallRule -DisplayName $RuleName -Direction Inbound -Action Allow `
        -Protocol TCP -LocalPort $Port -Profile Any -ErrorAction Stop | Out-Null
      $ruleAdded = $true
    }
  } catch {
    Write-Host "! could not add firewall rule: $($_.Exception.Message)" -ForegroundColor Yellow
  }
}

$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Any, $Port)
$listener.Start()
$addrs = Get-LanAddresses

Write-Host ''
Write-Host '==============================================================' -ForegroundColor Cyan
Write-Host ' win-access: temporary remote command access' -ForegroundColor Cyan
Write-Host '==============================================================' -ForegroundColor Cyan
Write-Host (' computer   : ' + $env:COMPUTERNAME + '  (user: ' + $env:USERNAME + ')')
Write-Host (' address    : ' + ($addrs -join ', '))
Write-Host (' port       : ' + $Port)
Write-Host (' token      : ' + $Token)
Write-Host (' timeout    : ' + $Timeout + ' s per command')
Write-Host '--------------------------------------------------------------'
Write-Host ' send the address + port + token to the agent, then leave this'
Write-Host ' window open. One client at a time. Stop with Ctrl+C.'
if (-not $isAdmin) {
  Write-Host ''
  Write-Host ' NOTE: not running as Administrator.' -ForegroundColor Yellow
  Write-Host ' If the first connection is refused, Windows Firewall is blocking it.' -ForegroundColor Yellow
  Write-Host ' Fix: close this, right-click PowerShell -> Run as administrator, run it again.' -ForegroundColor Yellow
  Write-Host '      (or in an admin prompt: New-NetFirewallRule -DisplayName win-access-temp' -ForegroundColor Yellow
  Write-Host ('       -Direction Inbound -Action Allow -Protocol TCP -LocalPort ' + $Port) -ForegroundColor Yellow
} elseif ($ruleAdded) {
  Write-Host (' firewall   : inbound TCP ' + $Port + ' opened (removed on exit)')
}
Write-Host '==============================================================' -ForegroundColor Cyan
Write-Host ''

$cwd = (Get-Location).ProviderPath

try {
  while ($true) {
    $client = $listener.AcceptTcpClient()
    $stamp = (Get-Date).ToString('HH:mm:ss')
    Write-Host "[$stamp] connection from $($client.Client.RemoteEndPoint)"

    $reader = $null; $writer = $null
    try {
      $stream = $client.GetStream()
      $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
      $writer = New-Object System.IO.StreamWriter($stream, (New-Object System.Text.UTF8Encoding($false)))
      $writer.NewLine = "`n"
      $writer.AutoFlush = $true

      $auth = $reader.ReadLine()
      if ($null -eq $auth -or -not $auth.StartsWith('AUTH ')) {
        $writer.WriteLine('ERR need AUTH <token>')
        continue
      }
      if ($auth.Substring(5).Trim() -cne $Token) {
        $writer.WriteLine('DENY')
        Write-Host "[$stamp] bad token, dropped"
        continue
      }
      $writer.WriteLine('OK ' + $env:COMPUTERNAME + ' ' + [System.Environment]::OSVersion.VersionString)

      $done = $false
      while (-not $done) {
        $line = $reader.ReadLine()
        if ($null -eq $line) { break }
        $line = $line.Trim()
        if (-not $line) { continue }

        $sp = $line.IndexOf(' ')
        if ($sp -lt 0) { $verb = $line.ToUpperInvariant(); $rest = '' }
        else { $verb = $line.Substring(0, $sp).ToUpperInvariant(); $rest = $line.Substring($sp + 1) }

        switch ($verb) {
          'PING' { $writer.WriteLine('PONG') }
          'PWD'  { $writer.WriteLine('D ' + (To-B64 $cwd)) }
          'CWD'  {
            $target = $cwd
            try { $target = From-B64 $rest } catch { }
            if (Test-Path -LiteralPath $target -PathType Container) {
              $cwd = (Resolve-Path -LiteralPath $target).ProviderPath
              $writer.WriteLine('D ' + (To-B64 $cwd))
            } else {
              $writer.WriteLine('E ' + (To-B64 "not a directory: $target"))
            }
          }
          'EXEC' {
            $script = ''
            try { $script = From-B64 $rest } catch {
              $writer.WriteLine('E ' + (To-B64 'bad base64 payload')); continue
            }
            $preview = ($script -replace "`r?`n", ' ; ')
            if ($preview.Length -gt 140) { $preview = $preview.Substring(0, 140) + '...' }
            Write-Host "[$stamp] exec: $preview"
            $r = Invoke-Remote -Script $script -Cwd $cwd -TimeoutSec $Timeout -MaxChars 400000
            $toFlag = 0; if ($r.TimedOut) { $toFlag = 1 }
            Send-Chunked -Writer $writer -Header ('R ' + $r.Code + ' ' + $toFlag) -Text $r.Text
          }
          'QUIT' { $writer.WriteLine('BYE'); $done = $true }
          default { $writer.WriteLine('E ' + (To-B64 "unknown verb: $verb")) }
        }
      }
    } catch {
      Write-Host "[$stamp] client error: $($_.Exception.Message)" -ForegroundColor Yellow
    } finally {
      if ($writer) { try { $writer.Flush() } catch { } }
      try { $client.Close() } catch { }
      Write-Host "[$stamp] disconnected"
    }
  }
} finally {
  try { $listener.Stop() } catch { }
  if ($ruleAdded) {
    try { Remove-NetFirewallRule -DisplayName $RuleName -ErrorAction SilentlyContinue } catch { }
  }
  Write-Host ''
  Write-Host 'win-access stopped.'
}
