#Requires -Version 5.1
<#
  win-ssh-temp.ps1 - temporary OpenSSH server on a Windows box
                (no install, no service, nothing permanent)

  Companion to win-exec.ps1. win-exec gives a slow command channel for the
  first minute; this hands over to real SSH when data has to move: scp/sftp,
  ssh tunnels, or an interactive shell (measured 90-100 MB/s on a 1 Gbit LAN
  against 1-5 MB/s over the base64 channel).

  What it does:
    1. finds sshd.exe (built-in %SystemRoot%\System32\OpenSSH, or the portable
       OpenSSH-Win64.zip next to this script, extracted to %ProgramData%\wa-ssh)
    2. installs the session public key into the logged-in user's
       .ssh\authorized_keys (same model as win-sshd-install; never the
       administrators_authorized_keys file), SYSTEM+user-only ACL
    3. opens the inbound port (any source by default; key-only auth is the
       boundary - use -RemoteAddress LocalSubnet to restrict it on a LAN)
    4. switches the OpenSSH default shell to PowerShell (saved and restored)
    5. starts sshd on 0.0.0.0:<Port> and prints READY with the IPv4 addresses
    6. after -LifeMinutes: stops sshd, closes the port, removes the key line,
       restores the shell and deletes the extracted binaries

  Usage (run it in a normal elevated console, leave the window open):
    powershell -NoProfile -ExecutionPolicy Bypass -File .\win-ssh-temp.ps1 -Port 2233 -LifeMinutes 30

  Or from memory, one line, no parameters (repo key, see below):
    irm https://mehdichamani.github.io/dotfiles/win-ssh-temp.ps1 | iex

  Or from memory with a one-shot key:
    & ([scriptblock]::Create((irm 'https://mehdichamani.github.io/dotfiles/win-ssh-temp.ps1'))) -PubKey 'ssh-ed25519 AAAA... wa-session' -Port 2233 -LifeMinutes 30

  Key selection, in order: -PubKey, -PubKeyFile / session.pub next to the
  script, then the public key committed in this repo (win-sshd-install.pub),
  downloaded and checked against the fingerprint pin below. The repo key is
  removed on teardown like any session key - but if the run is killed hard
  its line stays behind, so on a box you have to hand back afterwards use a
  one-shot key via -PubKey instead (its private half is discarded with the
  session, a leftover public line is then harmless).

  Options:
    -Port 2233              inbound TCP port (win-exec uses 2222)
    -LifeMinutes 30         auto stop; 0 disables the timer (Ctrl+C still works)
    -PubKey <line>          one-shot session public key as a single line
    -PubKeyFile <path>      default: session.pub next to this script, if present
    -PubKeyUrl <url>        where the repo public key is downloaded from
    -PinnedFingerprint <s>  expected SHA256 fingerprint of the repo key
                            (default: the pin in this file; '' = skip)
    -RemoteAddress <cidr>   default Any (works behind NAT/port-forwards,
                            whose source is never LocalSubnet); use
                            LocalSubnet on a trusted LAN to restrict it
    -Group wa-ssh           firewall rule group, purged on start and exit
    -KeepCmdShell           do not switch the OpenSSH default shell to PowerShell

  Files expected next to this script:
    session.pub           one line, the public key allowed to log in
    OpenSSH-Win64.zip     only needed when the box has no built-in sshd.exe

  Re-running is safe: a run that was killed hard leaves an sshd holding the
  port, a firewall rule and a key line behind; the next start removes all
  three before adding its own.

  Start it from a console, not from inside an SSH session: Windows OpenSSH
  puts each session in a job object and kills the whole process tree when the
  session ends, so sshd would die with the connection that started it.

  All output is English (Windows consoles cannot render Persian reliably).
#>
[CmdletBinding()]
param(
  [int]$Port = 2233,
  [int]$LifeMinutes = 30,
  [string]$PubKey = '',
  [string]$PubKeyFile,
  [string]$PubKeyUrl = 'https://raw.githubusercontent.com/mehdichamani/dotfiles/refs/heads/main/dot_config/scripts/win-sshd-install.pub',
  [string]$PinnedFingerprint = 'gfm2TFfCCKduk0HhQ88whLdSW7B7J2f4zPIblm+5D8Q',
  [string]$LogFile,
  [string]$Group = 'wa-ssh',
  [string]$RemoteAddress = 'Any',
  [switch]$KeepCmdShell
)

$ErrorActionPreference = 'Stop'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }
if (-not $LogFile)    { $LogFile    = Join-Path $env:ProgramData 'win-ssh.log' }
# $PSScriptRoot is empty when the script runs from a scriptblock (irm | iex)
$scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Join-Path $env:ProgramData 'wa-ssh-incoming' }
if (-not $PubKeyFile -and -not $PubKey) { $PubKeyFile = Join-Path $scriptDir 'session.pub' }

function Log([string]$m) {
  $line = '[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $m
  try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 } catch { }
  Write-Host $line
}

function Test-Admin {
  try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
      [Security.Principal.WindowsBuiltInRole]::Administrator)
  } catch { return $false }
}
function Test-KeyLine([string]$line) {
  # one public-key line only; a private key or multi-line blob never passes
  if ($line -match 'PRIVATE KEY') { return $false }
  return ($line.Trim() -match '^(ssh-ed25519|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|ssh-rsa)\s+[A-Za-z0-9+/]+={0,2}(\s+.*)?$')
}
function Get-KeyFingerprint([string]$line) {
  $parts = ($line.Trim() -split '\s+')
  $bytes = [Convert]::FromBase64String($parts[1])
  $sha   = [Security.Cryptography.SHA256]::Create()
  try   { $hash = $sha.ComputeHash($bytes) }
  finally { $sha.Dispose() }
  return ([Convert]::ToBase64String($hash).TrimEnd('='))
}

$sessionTag = 'wa-session'
$dir        = Join-Path $env:ProgramData 'wa-ssh'
$sshDirUser = Join-Path $env:USERPROFILE '.ssh'
$ak         = Join-Path $sshDirUser 'authorized_keys'
$legacyAk   = Join-Path $env:ProgramData 'ssh\administrators_authorized_keys'
$userSid    = $null
try { $userSid = (New-Object Security.Principal.NTAccount($env:USERNAME)).Translate([Security.Principal.SecurityIdentifier]).Value } catch { }
$grantUser  = if ($userSid) { '*{0}:F' -f $userSid } else { '{0}\{1}:F' -f $env:COMPUTERNAME, $env:USERNAME }
$cfg        = Join-Path $dir 'sshd_config_wa'
$sshdProc   = $null
$keyLine    = $null
$fwMode     = $null
$ruleName   = "wa-ssh-$Port"
$created    = $false
$portable   = $false
$mutex      = $null
$ownsMutex  = $false

try {
  Log ("win-ssh-temp start: host={0} user={1} port={2} life={3}m" -f $env:COMPUTERNAME, $env:USERNAME, $Port, $LifeMinutes)

  if (-not (Test-Admin)) { Log 'FATAL not elevated - right click PowerShell, Run as administrator'; exit 2 }
  Log 'elevated: yes'

  # One instance per box: a second launch (setup + logon) must not touch the session.
  try {
    $mutex = New-Object System.Threading.Mutex($false, 'Global\wa-ssh-session')
    $ownsMutex = $mutex.WaitOne(0)
  } catch { $ownsMutex = $true }
  if (-not $ownsMutex) { Log 'another instance is already running, nothing to do'; exit 0 }

  # a permanent install (win-sshd-install) can coexist on its own port, but
  # say so out loud - this session still owns the DefaultShell until it ends
  $permExe = Join-Path $env:ProgramFiles 'OpenSSH\sshd.exe'
  $permSvc = Get-Service sshd -ErrorAction SilentlyContinue
  if ((Test-Path $permExe) -or $permSvc) {
    Log "WARNING a permanent OpenSSH install seems present ($permExe, service sshd) - this temp session runs separately on port $Port and restores the previous DefaultShell on exit"
  }

  # ---------------------------------------------------------------- binaries --
  $builtin = Join-Path $env:SystemRoot 'System32\OpenSSH\sshd.exe'
  if (Test-Path $builtin) {
    $bin = Split-Path $builtin
    Log "sshd: built-in ($builtin)"
  } else {
    $zip = Join-Path $scriptDir 'OpenSSH-Win64.zip'
    if (-not (Test-Path $dir))       { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if (-not (Test-Path $scriptDir)) { New-Item -ItemType Directory -Path $scriptDir -Force | Out-Null }
    $bin = $dir
    $portable = $true
    $already = Test-Path (Join-Path $dir 'sshd.exe')
    if (-not $already -and -not (Test-Path $zip)) {
      # iex mode (or a plain file run): fetch the portable zip ourselves
      $zipUrl = 'https://github.com/PowerShell/Win32-OpenSSH/releases/latest/download/OpenSSH-Win64.zip'
      Log "no local OpenSSH-Win64.zip; downloading $zipUrl"
      try {
        Invoke-WebRequest -UseBasicParsing -Uri $zipUrl -OutFile $zip
      } catch {
        Log "FATAL no built-in sshd.exe, no extracted copy, download failed: $($_.Exception.Message)"
        exit 3
      }
    }
    if (-not $already) {
      Log "extracting $zip -> $dir"
      try { Expand-Archive -LiteralPath $zip -DestinationPath $dir -Force }
      catch {
        Log "Expand-Archive failed: $($_.Exception.Message)"
        $tar = Join-Path $env:SystemRoot 'System32\tar.exe'
        if (Test-Path $tar) {
          & $tar -xf $zip -C $dir
          if ($LASTEXITCODE) { throw "tar.exe failed with $LASTEXITCODE" }
        } else {
          Add-Type -AssemblyName System.IO.Compression.FileSystem
          [IO.Compression.ZipFile]::ExtractToDirectory($zip, $dir)
        }
      }
      $nested = Get-ChildItem -LiteralPath $dir -Directory -Filter 'OpenSSH-Win64' -ErrorAction SilentlyContinue
      if ($nested) { Copy-Item -Path (Join-Path $nested.FullName '*') -Destination $dir -Recurse -Force }
    }
    $builtin = Join-Path $dir 'sshd.exe'
    if (-not (Test-Path $builtin)) { Log 'FATAL sshd.exe not found after extraction'; exit 3 }
    Log "sshd: portable ($builtin)"
  }

  $keygen = Join-Path $bin 'ssh-keygen.exe'
  $sftp   = Join-Path $bin 'sftp-server.exe'

  # ---------------------------------------------------------------- host key --
  $hostKey = Join-Path $dir 'host_ed25519'
  if (-not (Test-Path $hostKey)) {
    & $keygen -q -t ed25519 -f $hostKey -N '""'
    if ($LASTEXITCODE) { throw "ssh-keygen failed with $LASTEXITCODE" }
  }
  Log 'host key: ok'
  $hostFp = ''
  try {
    $kgOut = (& $keygen -lf $hostKey 2>$null | Out-String)
    if ($kgOut -match 'SHA256:[A-Za-z0-9+/=]+') { $hostFp = $Matches[0] }
  } catch { }

  # ------------------------------------------------------------------ config --
  $conf = @"
Port $Port
ListenAddress 0.0.0.0
HostKey `"$hostKey`"
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
StrictModes no
# no AuthorizedKeysFile override: default user .ssh\authorized_keys,
# same key model as win-sshd-install (never administrators_authorized_keys)
AuthorizedKeysFile .ssh/authorized_keys
Subsystem sftp `"$sftp`"
LogLevel VERBOSE
"@
  Set-Content -LiteralPath $cfg -Value $conf -Encoding ASCII

  # -------------------------------------------------------- authorized keys --
  if (-not (Test-Path $sshDirUser)) { New-Item -ItemType Directory -Path $sshDirUser -Force | Out-Null }
  & icacls $sshDirUser /inheritance:r /grant $grantUser /grant 'SYSTEM:F' | Out-Null
  if ($LASTEXITCODE) { throw "icacls on $sshDirUser failed with $LASTEXITCODE" }
  if (-not (Test-Path $ak))     { New-Item -ItemType File -Path $ak -Force | Out-Null }
  # legacy cleanup: older temp runs put the key in administrators_authorized_keys
  if (Test-Path $legacyAk) {
    $legacyLeft = @(Get-Content -LiteralPath $legacyAk -ErrorAction SilentlyContinue | Where-Object { $_ -notmatch 'wa-session' })
    Set-Content -LiteralPath $legacyAk -Value $legacyLeft -Encoding ASCII
    Log 'authorized_keys: legacy administrators file cleaned of wa-session lines'
  }

  $raw = $null
  $keyFromRepo = $false
  if ($PubKey) {
    $raw = $PubKey.Trim()
    Log 'authorized_keys: session key from -PubKey parameter'
  } elseif ($PubKeyFile -and (Test-Path $PubKeyFile)) {
    $raw = (Get-Content -LiteralPath $PubKeyFile -Raw).Trim()
    Log "authorized_keys: session key from file $PubKeyFile"
  } else {
    $keyFromRepo = $true
    Log "authorized_keys: session key from repo ($PubKeyUrl)"
    Log 'WARNING this installs the repo main public key temporarily (removed on teardown; a hard-killed run leaves its line behind)'
    try {
      $resp = Invoke-WebRequest -UseBasicParsing -Uri $PubKeyUrl
      $raw  = $resp.Content
    } catch {
      Log "FATAL repo key download failed: $($_.Exception.Message) - pass -PubKey/-PubKeyFile, or check DNS/internet and re-run"
      exit 3
    }
  }
  if ($raw -is [byte[]]) { $raw = [Text.Encoding]::UTF8.GetString($raw) }
  if (-not $raw) { Log 'FATAL public key is empty'; exit 3 }
  $candidate = (($raw -replace "`r?`n", ' ') -replace '\s+', ' ').Trim()
  if (-not (Test-KeyLine $candidate)) {
    Log 'FATAL not a valid single-line public key (refusing to install it) - pass one ssh-ed25519/ecdsa/rsa public-key line via -PubKey or session.pub'
    exit 3
  }
  if ($keyFromRepo) {
    $fp = Get-KeyFingerprint $candidate
    Log "repo key fingerprint: SHA256:$fp"
    if ($PinnedFingerprint -and $fp -ne $PinnedFingerprint.TrimEnd('=')) {
      Log 'FATAL repo key fingerprint mismatch against the pin in this script - NOT installing'
      exit 3
    }
  }
  $keyParts = ($candidate -split '\s+') | Select-Object -First 2
  $keyLine = ($keyParts -join ' ') + ' ' + $sessionTag

  $lines = @()
  if (Test-Path $ak) { $lines = @(Get-Content -LiteralPath $ak | Where-Object { $_ -notmatch 'wa-session' }) }
  $lines += $keyLine
  Set-Content -LiteralPath $ak -Value $lines -Encoding ASCII
  & icacls $ak /inheritance:r /grant $grantUser /grant 'SYSTEM:F' | Out-Null
  if ($LASTEXITCODE) { throw "icacls failed with $LASTEXITCODE" }
  Log "authorized_keys: session key installed ($ak)"
  $created = $true

  # --------------------------------------------------------------- firewall --
  $fwMode = 'none'
  $netsec = Get-Command New-NetFirewallRule -ErrorAction SilentlyContinue
  if ($netsec) {
    try {
      Get-NetFirewallRule -Group $Group -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
      New-NetFirewallRule -DisplayName $ruleName -Group $Group -Direction Inbound -Action Allow `
        -Protocol TCP -LocalPort $Port -Profile Any -RemoteAddress $RemoteAddress -ErrorAction Stop | Out-Null
      $fwMode = 'netsecurity'
    } catch {
      Log "New-NetFirewallRule failed: $($_.Exception.Message)"
    }
  }
  if ($fwMode -eq 'none') {
    & netsh advfirewall firewall delete rule name=$ruleName | Out-Null
    $netshArgs = @('advfirewall', 'firewall', 'add', 'rule', "name=$ruleName", 'dir=in',
      'action=allow', 'protocol=TCP', "localport=$Port")
    if ($RemoteAddress -eq 'LocalSubnet') { $netshArgs += 'remoteip=localsubnet' }
    & netsh @netshArgs | Out-Null
    if ($LASTEXITCODE -eq 0) { $fwMode = 'netsh' } else { Log "netsh failed with $LASTEXITCODE (firewall may be disabled)" }
  }
  Log "firewall: $fwMode"

  # ------------------------------------------------------------- default shell
  # cmd.exe is the OpenSSH default on Windows; a temp session is far more
  # useful with PowerShell. The previous registry value is restored on teardown.
  $shellKey = 'HKLM:\SOFTWARE\OpenSSH'
  $shellPrev = $null
  $shellOptPrev = $null
  if (-not $KeepCmdShell) {
    try {
      if (Test-Path $shellKey) {
        $shellPrev = (Get-ItemProperty -Path $shellKey -Name DefaultShell -ErrorAction SilentlyContinue).DefaultShell
        $shellOptPrev = (Get-ItemProperty -Path $shellKey -Name DefaultShellCommandOption -ErrorAction SilentlyContinue).DefaultShellCommandOption
      } else {
        New-Item -Path $shellKey -Force | Out-Null
      }
      $pwshPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
      Set-ItemProperty -Path $shellKey -Name DefaultShell -Value $pwshPath
      Set-ItemProperty -Path $shellKey -Name DefaultShellCommandOption -Value '/c'
      Log "default shell: powershell ($pwshPath)"
    } catch { Log "default shell not changed: $($_.Exception.Message)" }
  }

  # ------------------------------------------------------------------ sshd ---
  # A previous run that was killed hard leaves its sshd.exe holding the port,
  # so clear only the instance that was started with our own config file.
  try {
    $stale = Get-CimInstance Win32_Process -Filter "Name='sshd.exe'" -ErrorAction SilentlyContinue |
      Where-Object { $_.CommandLine -and $_.CommandLine.Contains($cfg) }
    foreach ($p in @($stale)) {
      Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
      Log "sshd: stopped stale pid $($p.ProcessId)"
    }
    if ($stale) { Start-Sleep -Milliseconds 700 }
  } catch { }

  $sshdLog = Join-Path $env:ProgramData 'wa-ssh-sshd.log'
  $sshdProc = Start-Process -FilePath $builtin -ArgumentList @('-D', '-f', "`"$cfg`"", '-E', "`"$sshdLog`"") `
    -WindowStyle Hidden -PassThru
  Start-Sleep -Seconds 3

  $listen = $null
  try { $listen = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) } catch { }
  if (-not $listen -or $listen.Count -eq 0) {
    $ns = & netstat -ano 2>$null | Select-String -Pattern "[:.]$Port\s" | Select-String 'LISTENING'
    if ($ns) { $listen = @($ns) }
  }
  if (-not $listen) {
    Log 'FATAL sshd is not listening'
    if (Test-Path $sshdLog) { Get-Content -LiteralPath $sshdLog -Tail 15 | ForEach-Object { Log "  sshd: $_" } }
    exit 4
  }
  if (-not (Get-Process -Id $sshdProc.Id -ErrorAction SilentlyContinue)) {
    Log 'FATAL sshd process died right after start'
    if (Test-Path $sshdLog) { Get-Content -LiteralPath $sshdLog -Tail 15 | ForEach-Object { Log "  sshd: $_" } }
    exit 4
  }
  Log "sshd: listening on $Port (pid $($sshdProc.Id))"

  # ---------------------------------------------------------------- addresses
  $ips = @()
  try {
    $ips = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
      Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
      Select-Object -ExpandProperty IPAddress -Unique)
  } catch { }
  if (-not $ips -or $ips.Count -eq 0) {
    try {
      $ips = @([System.Net.Dns]::GetHostAddresses([System.Net.Dns]::GetHostName()) |
        Where-Object { $_.AddressFamily -eq 'InterNetwork' } |
        ForEach-Object { $_.IPAddressToString })
    } catch { }
  }
  if (-not $ips -or $ips.Count -eq 0) { $ips = @('unknown') }

  Log ("READY ip={0} port={1} user={2} key=wa-session" -f ($ips -join ','), $Port, $env:USERNAME)
  if ($keyFromRepo) {
    Log ("connect: ssh -p {0} {1}@{2}" -f $Port, $env:USERNAME, ($ips -join '|'))
  } else {
    Log ("connect: ssh -i <session key> -p {0} {1}@{2}" -f $Port, $env:USERNAME, ($ips -join '|'))
  }
  if ($hostFp) { Log "host key fingerprint: $hostFp" }

  # ---------------------------------------------------------------- watchdog --
  if ($LifeMinutes -gt 0) {
    $deadline = (Get-Date).AddMinutes($LifeMinutes)
    Log "auto stop at $($deadline.ToString('HH:mm'))"
  } else {
    $deadline = $null
    Log 'auto stop disabled (-LifeMinutes 0), stop with Ctrl+C'
  }
  while (-not $deadline -or (Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 15
    if (-not (Get-Process -Id $sshdProc.Id -ErrorAction SilentlyContinue)) { Log 'sshd exited early'; break }
  }
  if ($deadline) { Log 'lifetime reached' }
}
catch {
  Log "FATAL $($_.Exception.Message)"
}
finally {
  if ($created) {
    Log 'teardown start'
    try {
      if ($sshdProc -and (Get-Process -Id $sshdProc.Id -ErrorAction SilentlyContinue)) {
        Stop-Process -Id $sshdProc.Id -Force -ErrorAction SilentlyContinue
        Log 'sshd stopped'
      }
    } catch { Log "sshd stop failed: $($_.Exception.Message)" }

    try {
      if (Get-Command Get-NetFirewallRule -ErrorAction SilentlyContinue) {
        Get-NetFirewallRule -Group $Group -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
      }
      & netsh advfirewall firewall delete rule name=$ruleName | Out-Null
      Log 'firewall rule removed'
    } catch { Log "firewall cleanup failed: $($_.Exception.Message)" }

    try {
      foreach ($target in @($ak, $legacyAk)) {
        if (Test-Path $target) {
          $left = @(Get-Content -LiteralPath $target | Where-Object { $_ -notmatch 'wa-session' })
          Set-Content -LiteralPath $target -Value ($left -join "`r`n") -Encoding ASCII
          Log "authorized_keys: session key removed from $target (lines left: $($left.Count))"
        }
      }
    } catch { Log "authorized_keys cleanup failed: $($_.Exception.Message)" }

    try {
      $shellKey = 'HKLM:\SOFTWARE\OpenSSH'
      if (-not $KeepCmdShell -and (Test-Path $shellKey)) {
        if ($null -ne $shellPrev -and $shellPrev -ne '') {
          Set-ItemProperty -Path $shellKey -Name DefaultShell -Value $shellPrev
          if ($null -ne $shellOptPrev -and $shellOptPrev -ne '') {
            Set-ItemProperty -Path $shellKey -Name DefaultShellCommandOption -Value $shellOptPrev
          }
          Log 'default shell: previous value restored'
        } else {
          Remove-ItemProperty -Path $shellKey -Name DefaultShell -ErrorAction SilentlyContinue
          Remove-ItemProperty -Path $shellKey -Name DefaultShellCommandOption -ErrorAction SilentlyContinue
          Log 'default shell: back to cmd'
        }
      }
    } catch { Log "shell cleanup failed: $($_.Exception.Message)" }

    try {
      if ($portable -and (Test-Path $dir)) {
        Start-Sleep -Milliseconds 700
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction Stop
        Log "removed $dir"
      }
    } catch { Log "temp dir cleanup failed: $($_.Exception.Message)" }

    Log 'DONE'
  } else {
    Log 'nothing to tear down (no session was created by this run)'
  }

  if ($ownsMutex) { try { $mutex.ReleaseMutex() } catch { } }
}
