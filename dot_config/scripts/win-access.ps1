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
    -Life 30        stop by itself after N minutes (0 = until Ctrl+C)
    -Idle 120       drop a client that sends nothing for N seconds

  Stop with Ctrl+C. The inbound firewall rule is removed on exit, and rules
  left behind by a crashed run are purged on the next start (they all carry
  the group name "win-access").
#>
[CmdletBinding()]
param(
  [int]$Port = 2222,
  [string]$Token = '',
  [int]$Timeout = 300,
  [int]$Life = 0,
  [int]$Idle = 120,
  [string]$Group = 'win-access'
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
$fwMode = 'none'

function Remove-WaRules {
  param([string]$Keep = '')
  if (Get-Command Get-NetFirewallRule -ErrorAction SilentlyContinue) {
    try {
      $rules = @(Get-NetFirewallRule -Group $Group -ErrorAction SilentlyContinue)
      if ($Keep) { $rules = @($rules | Where-Object { $_.DisplayName -ne $Keep }) }
      $rules | Remove-NetFirewallRule -ErrorAction SilentlyContinue
    } catch { }
  } else {
    try { & netsh advfirewall firewall delete rule name=all group=$Group | Out-Null } catch { }
  }
}

function Remove-WaRule {
  param([string]$Name)
  if (Get-Command Remove-NetFirewallRule -ErrorAction SilentlyContinue) {
    try { Get-NetFirewallRule -DisplayName $Name -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue } catch { }
  } else {
    try { & netsh advfirewall firewall delete rule name=$Name | Out-Null } catch { }
  }
}

if ($isAdmin) {
  # A crashed run leaves its rule behind; clear the group, but keep a rule with
  # our own name so two instances on different ports do not steal each other.
  Remove-WaRules -Keep $RuleName
  $haveRule = $false
  if (Get-Command Get-NetFirewallRule -ErrorAction SilentlyContinue) {
    try { $haveRule = [bool](Get-NetFirewallRule -DisplayName $RuleName -ErrorAction SilentlyContinue) } catch { }
  }
  if (-not $haveRule -and (Get-Command New-NetFirewallRule -ErrorAction SilentlyContinue)) {
    try {
      New-NetFirewallRule -DisplayName $RuleName -Group $Group -Direction Inbound -Action Allow `
        -Protocol TCP -LocalPort $Port -Profile Any -ErrorAction Stop | Out-Null
      $ruleAdded = $true
      $fwMode = 'netsecurity'
    } catch {
      Write-Host "! could not add firewall rule: $($_.Exception.Message)" -ForegroundColor Yellow
    }
  } elseif ($haveRule) {
    $ruleAdded = $true
    $fwMode = 'netsecurity (existing)'
  }
  if (-not $ruleAdded) {
    try { & netsh advfirewall firewall delete rule name=$RuleName | Out-Null } catch { }
    & netsh advfirewall firewall add rule name=$RuleName group=$Group dir=in action=allow protocol=TCP localport=$Port | Out-Null
    if ($LASTEXITCODE -eq 0) { $ruleAdded = $true; $fwMode = 'netsh' }
    else { Write-Host '! netsh could not add the firewall rule (firewall may be disabled)' -ForegroundColor Yellow }
  }
}

$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Any, $Port)
$listener.Start()
$addrs = Get-LanAddresses

$deadline = $null
if ($Life -gt 0) { $deadline = (Get-Date).AddMinutes($Life) }

Write-Host ''
Write-Host '==============================================================' -ForegroundColor Cyan
Write-Host ' win-access: temporary remote command access' -ForegroundColor Cyan
Write-Host '==============================================================' -ForegroundColor Cyan
Write-Host (' computer   : ' + $env:COMPUTERNAME + '  (user: ' + $env:USERNAME + ')')
Write-Host (' elevation  : ' + $(if ($isAdmin) { 'admin (firewall rule handled)' } else { 'user (no firewall rule)' }))
Write-Host (' address    : ' + ($addrs -join ', '))
Write-Host (' port       : ' + $Port)
Write-Host (' token      : ' + $Token)
Write-Host (' timeout    : ' + $Timeout + ' s per command, ' + $Idle + ' s idle')
Write-Host (' lifetime   : ' + $(if ($deadline) { $Life.ToString() + ' min, stops at ' + $deadline.ToString('HH:mm') } else { 'until Ctrl+C' }))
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
  Write-Host (' firewall   : inbound TCP ' + $Port + ' opened via ' + $fwMode + ' (removed on exit)')
}
Write-Host '==============================================================' -ForegroundColor Cyan
Write-Host ''

$cwd = (Get-Location).ProviderPath

try {
  while ($true) {
    if ($deadline -and (Get-Date) -ge $deadline) {
      Write-Host ('[' + (Get-Date).ToString('HH:mm:ss') + '] lifetime reached, stopping')
      break
    }

    # Pending() instead of a blocking AcceptTcpClient() so Ctrl+C and the
    # lifetime check keep working while nobody is connected.
    try { $hasClient = $listener.Pending() } catch { if ($deadline -and (Get-Date) -ge $deadline) { break } else { throw } }
    if (-not $hasClient) { Start-Sleep -Milliseconds 250; continue }

    $client = $listener.AcceptTcpClient()
    $stamp = (Get-Date).ToString('HH:mm:ss')
    Write-Host "[$stamp] connection from $($client.Client.RemoteEndPoint)"

    $reader = $null; $writer = $null
    try {
      $stream = $client.GetStream()
      # A client that connects and then says nothing must not hold the slot.
      $client.ReceiveTimeout = [Math]::Min($Idle, 20) * 1000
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
      $client.ReceiveTimeout = $Idle * 1000
      $sessionTimeout = $Timeout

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
            $r = Invoke-Remote -Script $script -Cwd $cwd -TimeoutSec $sessionTimeout -MaxChars 400000
            $toFlag = 0; if ($r.TimedOut) { $toFlag = 1 }
            Send-Chunked -Writer $writer -Header ('R ' + $r.Code + ' ' + $toFlag) -Text $r.Text
          }
          'TIMEOUT' {
            # Raise the per-command limit for this connection (long transfers).
            $sec = 0
            if ([int]::TryParse($rest.Trim(), [ref]$sec) -and $sec -gt 0) {
              $sessionTimeout = $sec
              $writer.WriteLine('T ' + $sessionTimeout)
            } else {
              $writer.WriteLine('E ' + (To-B64 'TIMEOUT needs a positive number of seconds'))
            }
          }
          'QUIT' { $writer.WriteLine('BYE'); $done = $true }
          default { $writer.WriteLine('E ' + (To-B64 "unknown verb: $verb")) }
        }
      }
    } catch {
      $msg = $_.Exception.Message
      if ($msg -match 'timed out|timeout') {
        Write-Host "[$stamp] client idle too long, dropped" -ForegroundColor Yellow
      } else {
        Write-Host "[$stamp] client error: $msg" -ForegroundColor Yellow
      }
    } finally {
      if ($writer) { try { $writer.Flush() } catch { } }
      try { $client.Close() } catch { }
      Write-Host "[$stamp] disconnected"
    }
  }
} finally {
  try { $listener.Stop() } catch { }
  # Only our own rule here; leftovers from crashed runs were purged at startup.
  if ($ruleAdded) { try { Remove-WaRule -Name $RuleName } catch { } }
  Write-Host ''
  Write-Host 'win-access stopped.'
}
