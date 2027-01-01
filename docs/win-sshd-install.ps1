#Requires -Version 5.1
<#
  win-sshd-install.ps1 - permanent OpenSSH server on a fresh Windows 10/11 box

  Bootstrap for a machine you cannot reach yet: no SSH, no file-transfer tool,
  nobody types or pastes a public key. One short command on the Windows box is
  the only human input; everything else is downloaded by this script:

    irm https://mehdichamani.github.io/dotfiles/win-sshd-install.ps1 | iex

  What it does (idempotent - a second run skips finished stages):
    1. elevates itself through UAC if it was not started as an administrator
       (click Yes; when run via iex it first downloads itself to %TEMP%)
    2. sets the active network profile to Private
    3. downloads the bootstrap public key (win-sshd-install.pub, next to this script in
       the repo), verifies its SHA256 fingerprint against the pin below, and
       installs it into <target user>\.ssh\authorized_keys with the
       SYSTEM+user-only ACL OpenSSH expects. -PubKey passes a literal key line,
       -PubKeyFile uses a local copy instead; -NoKey installs password-only access
    4. removes the built-in OpenSSH capabilities (8/9, no post-quantum kex)
       and installs Microsoft.OpenSSH.Preview 10.4 (from winget, or from a
       local MSI with -OpenSshMsiPath), which has the hybrid ML-KEM key
       exchange (mlkem768x25519-sha256)
    5. downloads the latest PowerShell 7 LTS MSI in parallel with winget (or
       installs -PwshMsiPath) and sets it as the OpenSSH DefaultShell - never
       the WindowsApps MSIX
    6. edits C:\ProgramData\ssh\sshd_config (with a timestamped .bak backup):
       the global Match block stays commented out, so the key above is read
       from the user's own .ssh\authorized_keys. Password fallback is on by
       default as a recovery path; -NoPassword (or -OnlyKey) closes it (both
       password methods)
    7. makes the sshd service Automatic, ensures a Private-profile firewall
       rule, restarts sshd once and verifies it with sshd -T
    8. prints a READY banner: addresses, user, port and the exact ssh command

  The public key in the repo is a PUBLIC key: publishing it is safe, and the
  private half never leaves the Linux box that owns it. Removing the file from
  GitHub does NOT revoke copies already installed on machines - delete the
  line from their authorized_keys too. Microsoft.OpenSSH.Preview is officially
  a non-production build; that is the accepted trade for ML-KEM here.

  Options:
    -Port 22                 sshd port
    -UserName <name>         account that receives the key (default: the
                             logged-in user running this script)
    -PubKeyUrl <url>         where to download win-sshd-install.pub from
    -PinnedFingerprint <s>   expected SHA256 fingerprint of the downloaded
                             key (default: the pin in this file; '' = skip).
                             A mismatch from the URL aborts the install.
    -PubKey "<key line>"     literal public key line (e.g. "ssh-ed25519 AAAA... me@host");
                             the fingerprint pin is only enforced for the URL
    -PubKeyFile <path>       use this local public-key file instead of the URL
    -NoKey                   install no key (password-only), .ssh still created
    -NoPassword              PasswordAuthentication and KbdInteractiveAuthentication
                             both off (default is on); -OnlyKey is a kept alias
    -OpenSshMsiPath <path>   install OpenSSH from this local MSI
                             (OpenSSH-Win64-v10.4.0.0.msi) instead of winget
    -PwshMsiPath <path>      install PowerShell 7 from this local MSI instead of
                             downloading the latest LTS
    -SkipPwsh                do not install PowerShell 7; DefaultShell stays
                             on Windows PowerShell 5.1

  Two-stage fallback (only if running via iex misbehaves on a given box -
  elevation, $PSScriptRoot and error traces are all nicer from a file):
    1. download this script to C:\wa
    2. in an admin terminal:
         powershell -NoProfile -ExecutionPolicy Bypass -File C:\wa\win-sshd-install.ps1
       with flags, e.g.:
         ... -OpenSshMsiPath C:\wa\OpenSSH-Win64-v10.4.0.0.msi
             -PwshMsiPath C:\wa\PowerShell-7.6.11-win-x64.msi
             -PubKey "ssh-ed25519 AAAA... me@host" -NoPassword

  All output is English (Windows consoles cannot render Persian reliably).
#>
[CmdletBinding()]
param(
  [int]$Port = 22,
  [string]$UserName = $env:USERNAME,
  [string]$PubKeyUrl = 'https://raw.githubusercontent.com/mehdichamani/dotfiles/refs/heads/main/dot_config/scripts/win-sshd-install.pub',
  [string]$PinnedFingerprint = 'gfm2TFfCCKduk0HhQ88whLdSW7B7J2f4zPIblm+5D8Q',
  [string]$PubKey = '',
  [string]$PubKeyFile = '',
  [string]$OpenSshMsiPath = '',
  [string]$PwshMsiPath = '',
  [switch]$NoKey,
  [switch]$NoPassword,
  [switch]$OnlyKey,
  [switch]$SkipPwsh
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

$ScriptUrl     = 'https://raw.githubusercontent.com/mehdichamani/dotfiles/refs/heads/main/dot_config/scripts/win-sshd-install.ps1'
$LogFile       = Join-Path $env:ProgramData 'win-sshd.log'
$PwshDir       = Join-Path $env:ProgramFiles 'PowerShell\7'
$PwshExe       = Join-Path $PwshDir 'pwsh.exe'
$PwshFallbackVersion = '7.6.11'
$PwshFallbackUrl = 'https://github.com/PowerShell/PowerShell/releases/download/v7.6.11/PowerShell-7.6.11-win-x64.msi'
$SshdExe       = Join-Path $env:ProgramFiles 'OpenSSH\sshd.exe'
$sw            = [Diagnostics.Stopwatch]::StartNew()

function Log([string]$m) {
  $line = '[{0} +{1}s] {2}' -f (Get-Date -Format 'HH:mm:ss'), [int]$sw.Elapsed.TotalSeconds, $m
  try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 } catch { }
  Write-Host $line
}
function Stage([string]$m) { Log "== $m" }
function Test-Admin {
  try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
      [Security.Principal.WindowsBuiltInRole]::Administrator)
  } catch { return $false }
}
function Get-KeyFingerprint([string]$line) {
  $parts = ($line.Trim() -split '\s+')
  $bytes = [Convert]::FromBase64String($parts[1])
  $sha   = [Security.Cryptography.SHA256]::Create()
  try   { $hash = $sha.ComputeHash($bytes) }
  finally { $sha.Dispose() }
  return ([Convert]::ToBase64String($hash).TrimEnd('='))
}
function Test-KeyLine([string]$line) {
  # one public-key line only; a private key or multi-line blob never passes
  if ($line -match 'PRIVATE KEY') { return $false }
  return ($line.Trim() -match '^(ssh-ed25519|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|ssh-rsa)\s+[A-Za-z0-9+/]+={0,2}(\s+.*)?$')
}
function Normalize-KeyLine([string]$line) {
  $p = (($line.Trim() -split '\s+') | Select-Object -First 2)
  return ($p -join ' ') + ' win-sshd-bootstrap'
}
function Invoke-Capture([string]$Exe, [string[]]$ArgList) {
  # sshd writes its version (and -T output) to stderr. Piping native stderr
  # through the PowerShell pipeline turns it into NativeCommandError records
  # on Windows PowerShell 5.1 (visible, and terminating under EAP=Stop), so
  # capture stdout+stderr through temp files instead.
  $tag = [guid]::NewGuid().ToString('N')
  $out = Join-Path $env:TEMP "win-sshd-$tag.out"
  $err = Join-Path $env:TEMP "win-sshd-$tag.err"
  try {
    $p = Start-Process -FilePath $Exe -ArgumentList $ArgList -NoNewWindow -Wait -PassThru `
      -RedirectStandardOutput $out -RedirectStandardError $err
    $txt = ''
    if (Test-Path -LiteralPath $out) { $txt += (Get-Content -LiteralPath $out -Raw) }
    if (Test-Path -LiteralPath $err) { $txt += (Get-Content -LiteralPath $err -Raw) }
    return $txt
  } catch { return '' }
  finally {
    Remove-Item -LiteralPath $out, $err -Force -ErrorAction SilentlyContinue
  }
}

function Get-LatestPwshLts {
  # Latest stable PowerShell release whose minor version is even (LTS line:
  # 7.2, 7.4, 7.6, ...). Falls back to the pinned URL if GitHub is unreachable.
  try {
    $rels = @(Invoke-RestMethod -Uri 'https://api.github.com/repos/PowerShell/PowerShell/releases?per_page=40' `
      -Headers @{ 'User-Agent' = 'win-sshd-install' } -TimeoutSec 20)
    $best = $null
    foreach ($r in $rels) {
      if ($r.prerelease -or $r.draft) { continue }
      if ($r.tag_name -notmatch '^v(\d+)\.(\d+)\.(\d+)$') { continue }
      if (([int]$Matches[2] % 2) -ne 0) { continue }
      $ver = [version]("$($Matches[1]).$($Matches[2]).$($Matches[3])")
      if (-not $best -or $ver -gt $best.Ver) { $best = @{ Ver = $ver; Tag = $r.tag_name } }
    }
    if ($best) {
      $asset = @($rels | Where-Object { $_.tag_name -eq $best.Tag } |
        ForEach-Object { $_.assets } | Where-Object { $_.name -match '^PowerShell-[\d.]+-win-x64\.msi$' } |
        Select-Object -First 1)
      if ($asset) {
        return @{ Version = $best.Ver.ToString(); Url = $asset[0].browser_download_url }
      }
    }
    Log 'GitHub API returned no usable LTS release - using fallback PowerShell URL'
  } catch {
    Log "latest-LTS lookup failed ($($_.Exception.Message)) - using fallback PowerShell URL"
  }
  return @{ Version = $PwshFallbackVersion; Url = $PwshFallbackUrl }
}

try {
  Log ("win-sshd-install start: host={0} user={1} target-user={2} port={3} NoKey={4} NoPassword={5} OnlyKey={6} SkipPwsh={7} PubKey={8} PubKeyFile={9} OpenSshMsiPath={10} PwshMsiPath={11}" -f `
    $env:COMPUTERNAME, $env:USERNAME, $UserName, $Port, $NoKey, $NoPassword, $OnlyKey, $SkipPwsh, `
    [bool]$PubKey, $PubKeyFile, $OpenSshMsiPath, $PwshMsiPath)
  $passwordOff = [bool]($NoPassword -or $OnlyKey)
  if ($NoKey -and $passwordOff) { throw '-NoKey and -NoPassword/-OnlyKey contradict each other (no key, but password off)' }

  # ------------------------------------------------------------- self-elevate --
  if (-not (Test-Admin)) {
    Stage 'not elevated - relaunching through UAC (click Yes)'
    $selfPath = $PSCommandPath
    if (-not $selfPath) {
      # running from a scriptblock (irm | iex): save a real file first
      $selfPath = Join-Path $env:TEMP 'win-sshd-install.ps1'
      Log "running from memory; downloading this script to $selfPath"
      Invoke-WebRequest -UseBasicParsing -Uri $ScriptUrl -OutFile $selfPath
      try { Unblock-File -LiteralPath $selfPath } catch { }
    }
    $exe = (Get-Process -Id $PID).Path
    if (-not $exe) { $exe = 'powershell.exe' }
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$selfPath`"",
      '-Port', "$Port", '-UserName', "`"$UserName`"", '-PubKeyUrl', "`"$PubKeyUrl`"",
      '-PinnedFingerprint', "`"$PinnedFingerprint`"")
    if ($PubKey)         { $argList += @('-PubKey', "`"$PubKey`"") }
    if ($PubKeyFile)     { $argList += @('-PubKeyFile', "`"$PubKeyFile`"") }
    if ($OpenSshMsiPath) { $argList += @('-OpenSshMsiPath', "`"$OpenSshMsiPath`"") }
    if ($PwshMsiPath)    { $argList += @('-PwshMsiPath', "`"$PwshMsiPath`"") }
    if ($NoKey)          { $argList += '-NoKey' }
    if ($NoPassword)     { $argList += '-NoPassword' }
    if ($OnlyKey)        { $argList += '-OnlyKey' }
    if ($SkipPwsh)       { $argList += '-SkipPwsh' }
    $child = Start-Process -FilePath $exe -ArgumentList $argList -Verb RunAs -Wait -PassThru
    Log "elevated run finished with exit code $($child.ExitCode)"
    exit $child.ExitCode
  }
  Log 'elevated: yes'

  # ------------------------------------------------ temp session must be off --
  $probe = $null
  try {
    $probe = New-Object System.Threading.Mutex($false, 'Global\wa-ssh-session')
    if (-not $probe.WaitOne(0)) {
      throw 'a temporary win-ssh-temp session is running on this box - stop it first (Ctrl+C in its window), then re-run'
    }
    $probe.ReleaseMutex()
  } catch [System.Threading.AbandonedMutexException] {
    Log 'temp-session probe: abandoned mutex cleared'
  } catch {
    if ($_.Exception.Message -like '*temporary win-ssh-temp*') { throw }
    Log "temp-session probe skipped: $($_.Exception.Message)"
  } finally {
    if ($probe) { $probe.Dispose() }
  }

  # ------------------------------------------------------------ profile dir -
  Stage 'target user profile'
  $sid = $null; $profilePath = $null
  try {
    $acct = New-Object Security.Principal.NTAccount($UserName)
    $sid  = $acct.Translate([Security.Principal.SecurityIdentifier]).Value
    $prof = Get-CimInstance Win32_UserProfile -ErrorAction Stop |
      Where-Object { $_.SID -eq $sid } | Select-Object -First 1
    if ($prof) { $profilePath = $prof.LocalPath }
  } catch { Log "profile lookup by SID failed: $($_.Exception.Message)" }
  if (-not $profilePath -and $UserName -eq $env:USERNAME) { $profilePath = $env:USERPROFILE }
  if (-not $profilePath) { throw "no profile found for user '$UserName' - log in as that user once, then re-run" }
  $sshDir  = Join-Path $profilePath '.ssh'
  $akPath  = Join-Path $sshDir 'authorized_keys'
  Log "profile: $profilePath (sid $sid)"

  if (-not (Test-Path $sshDir)) { New-Item -ItemType Directory -Path $sshDir -Force | Out-Null }
  & icacls $sshDir /inheritance:r /grant "*$sid`:F" /grant 'SYSTEM:F' | Out-Null
  if ($LASTEXITCODE) { throw "icacls on $sshDir failed with $LASTEXITCODE" }
  Log ".ssh ready: $sshDir"

  # ------------------------------------------------------------------- keys --
  $keyFingerprint = $null
  if (-not $NoKey) {
    Stage 'public key'
    $raw = $null; $fromUrl = $false; $literal = $false
    if ($PubKey) {
      $raw = $PubKey; $literal = $true
      Log 'key source: literal -PubKey'
      $nonEmpty = @($raw.Trim() -split "`r?`n" | Where-Object { $_.Trim() })
      if ($nonEmpty.Count -ne 1) { throw '-PubKey must contain exactly one public-key line' }
    } elseif ($PubKeyFile) {
      if (-not (Test-Path -LiteralPath $PubKeyFile)) { throw "public key file missing: $PubKeyFile" }
      $raw = Get-Content -LiteralPath $PubKeyFile -Raw
      Log "key source: file $PubKeyFile"
    } else {
      Log "key source: $PubKeyUrl"
      try {
        $resp = Invoke-WebRequest -UseBasicParsing -Uri $PubKeyUrl
        $raw  = $resp.Content
      } catch {
        throw "key download failed ($($_.Exception.Message)) - check DNS/internet, or re-run with -NoKey for password-only install"
      }
      $fromUrl = $true
    }
    if ($raw -is [byte[]]) { $raw = [Text.Encoding]::UTF8.GetString($raw) }
    if ($literal -and $raw.Trim() -match "`n") { throw '-PubKey must contain exactly one public-key line' }
    $keyLine = (($raw.Trim() -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -First 1)
    if (-not $keyLine -or -not (Test-KeyLine $keyLine)) {
      throw 'public key text is not a single valid public-key line - refusing to install it'
    }
    $keyLine        = Normalize-KeyLine $keyLine
    $keyFingerprint = Get-KeyFingerprint $keyLine
    Log "key fingerprint: SHA256:$keyFingerprint"
    if ($PinnedFingerprint -and $keyFingerprint -ne $PinnedFingerprint.TrimEnd('=')) {
      if ($fromUrl) { throw "fingerprint mismatch against the pin in this script - NOT installing (expected $PinnedFingerprint)" }
      Log "WARNING fingerprint differs from the built-in pin (custom -PubKey/-PubKeyFile, continuing)"
    }

    $existing = @()
    if (Test-Path -LiteralPath $akPath) { $existing = @(Get-Content -LiteralPath $akPath -ErrorAction SilentlyContinue) }
    $alreadyThere = $existing | Where-Object {
      $p = ($_ -split '\s+'); $p.Count -ge 2 -and $p[1] -eq ($keyLine -split '\s+')[1]
    }
    $lines = @($existing) + @($keyLine)
    if (-not $alreadyThere) {
      $utf8 = New-Object Text.UTF8Encoding($false)
      [IO.File]::WriteAllLines($akPath, [string[]]$lines, $utf8)
      Log "key installed: $akPath"
    } else {
      Log "key already present in $akPath (left unchanged)"
    }
    & icacls $akPath /inheritance:r /grant "*$sid`:F" /grant 'SYSTEM:F' | Out-Null
    if ($LASTEXITCODE) { throw "icacls on $akPath failed with $LASTEXITCODE" }
  } else {
    Log 'key install skipped (-NoKey): password-only mode, .ssh directory still created for a later scp'
  }

  # --------------------------------------------------- parallel pwsh download -
  # Independent of the OpenSSH install below, so fetch it in the background now.
  $pwshJob     = $null
  $pwshMsi     = ''
  $pwshInstall = $false
  if (-not $SkipPwsh) {
    if ($PwshMsiPath) {
      if (-not (Test-Path -LiteralPath $PwshMsiPath)) { throw "PowerShell MSI missing: $PwshMsiPath" }
      $pwshMsi = (Resolve-Path -LiteralPath $PwshMsiPath).Path
      $pwshInstall = $true
      Log "PowerShell MSI: local $pwshMsi"
    } elseif (-not (Test-Path $PwshExe)) {
      $pwshInstall = $true
      $pwshLts = Get-LatestPwshLts
      $pwshUrl = $pwshLts.Url
      $pwshMsi = Join-Path $env:TEMP ("PowerShell-{0}-win-x64.msi" -f $pwshLts.Version)
      Stage "PowerShell $($pwshLts.Version) LTS MSI download (background, while OpenSSH installs)"
      if (Test-Path $pwshMsi) { Remove-Item -LiteralPath $pwshMsi -Force -ErrorAction SilentlyContinue }
      $pwshJob = Start-Job -ScriptBlock {
        param($Url, $Out)
        if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
          & curl.exe -s -L --fail --retry 3 -o $Out $Url
          if ($LASTEXITCODE) { throw "curl.exe exited $LASTEXITCODE" }
        } else {
          try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }
          (New-Object Net.WebClient).DownloadFile($Url, $Out)
        }
      } -ArgumentList $pwshUrl, $pwshMsi
    }
  }

  # ------------------------------------------------------------- OpenSSH ------
  Stage 'OpenSSH (Microsoft.OpenSSH.Preview 10.4 via winget)'
  $sshdOk = $false
  if (Test-Path $SshdExe) {
    $ver = (Invoke-Capture $SshdExe @('-V')).Trim()
    if ($ver -match 'OpenSSH_for_Windows_10\.4') { $sshdOk = $true; Log "already installed: $ver" }
    else { Log "existing sshd is not 10.4 ($ver) - reinstalling" }
  }
  if (-not $sshdOk) {
    foreach ($cap in 'OpenSSH.Server~~~~0.0.1.0', 'OpenSSH.Client~~~~0.0.1.0') {
      try {
        $c = Get-WindowsCapability -Online -Name $cap -ErrorAction SilentlyContinue
        if ($c -and $c.State -ne 'NotPresent') {
          Log "removing built-in capability $cap"
          Remove-WindowsCapability -Online -Name $cap -ErrorAction Stop | Out-Null
        }
      } catch { Log "capability $cap not removed ($($_.Exception.Message)) - continuing" }
    }
    if ($OpenSshMsiPath) {
      if (-not (Test-Path -LiteralPath $OpenSshMsiPath)) { throw "OpenSSH MSI missing: $OpenSshMsiPath" }
      $sshMsi = (Resolve-Path -LiteralPath $OpenSshMsiPath).Path
      Log "OpenSSH MSI: local $sshMsi (quiet install)"
      if (Get-Command winget -ErrorAction SilentlyContinue) {
        & winget uninstall --id Microsoft.OpenSSH.Preview -e --source winget --accept-source-agreements --disable-interactivity | Out-Null
      }
      $sshProc = Start-Process msiexec.exe -ArgumentList '/i', "`"$sshMsi`"", '/qn', '/norestart' -Wait -PassThru
      if ($sshProc.ExitCode -ne 0 -and $sshProc.ExitCode -ne 3010) {
        throw "OpenSSH MSI failed with exit code $($sshProc.ExitCode)"
      }
    } else {
      if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        throw 'winget not found - install "App Installer" from the Microsoft Store, pass -OpenSshMsiPath, or re-run'
      }
      # --source winget on purpose: a broken msstore source (certificate
      # mismatch 0x8a15005e, seen in containers/sandboxes) fails the whole
      # install even though the package itself is in the winget source
      & winget uninstall --id Microsoft.OpenSSH.Preview -e --source winget --accept-source-agreements --disable-interactivity | Out-Null
      Log 'winget install Microsoft.OpenSSH.Preview (source winget) ...'
      & winget install --id Microsoft.OpenSSH.Preview -e --source winget --accept-package-agreements --accept-source-agreements --disable-interactivity
      if ($LASTEXITCODE) { throw "winget install failed with exit code $LASTEXITCODE (if code is 0x8a15005e/-1978335138 the winget source itself is unreachable - check DNS/proxy and re-run, or pass -OpenSshMsiPath)" }
    }
    $env:Path = ([Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
                [Environment]::GetEnvironmentVariable('Path', 'User'))
    if (-not (Test-Path $SshdExe)) { throw "sshd.exe still missing at $SshdExe after OpenSSH install" }
    $ver = (Invoke-Capture $SshdExe @('-V')).Trim()
    Log "installed: $ver"
    if ($ver -notmatch 'OpenSSH_for_Windows_10\.4') { Log 'WARNING sshd version is not 10.4 - ML-KEM may be missing' }
    try {
      $sshClient = @(where.exe ssh 2>$null | Select-Object -First 1)
      if ($sshClient -match 'System32\\OpenSSH') {
        Log "WARNING 'where ssh' resolves to the old built-in client ($sshClient) - the server is unaffected, but ssh/scp on this box use the old client"
      }
    } catch { }
  }

  # ----------------------------------------------------------------- pwsh 7 ---
  $defaultShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  if ($pwshInstall) {
    if ($pwshJob) {
      Stage 'PowerShell LTS MSI (join background download)'
      $null = Wait-Job $pwshJob
      $jobState = $pwshJob.State
      $jobOut = Receive-Job $pwshJob -ErrorAction SilentlyContinue
      Remove-Job $pwshJob -Force -ErrorAction SilentlyContinue
      if ($jobState -eq 'Failed' -or -not (Test-Path $pwshMsi)) {
        throw "PowerShell MSI download failed (state=$jobState $jobOut) - if GitHub is blocked, download the MSI elsewhere and pass -PwshMsiPath"
      }
    }
    if (-not (Test-Path -LiteralPath $pwshMsi)) { throw "PowerShell MSI missing: $pwshMsi" }
    Log "installing PowerShell MSI: $pwshMsi (msiexec /qn)"
    $msi = Start-Process msiexec.exe -ArgumentList '/i', "`"$pwshMsi`"", '/qn', '/norestart', 'ADD_PATH=1' -Wait -PassThru
    if ($msi.ExitCode -ne 0 -and $msi.ExitCode -ne 3010) { throw "msiexec failed with exit code $($msi.ExitCode)" }
  }
  if (-not $SkipPwsh) {
    if (-not (Test-Path $PwshExe)) { throw "pwsh.exe still missing at $PwshExe - DefaultShell not changed" }
    $pv = (& $PwshExe -NoProfile -Command '$PSVersionTable.PSVersion.ToString()')
    Log "pwsh: $pv ($PwshExe)"
    $defaultShell = $PwshExe
  } else {
    Log 'pwsh install skipped (-SkipPwsh)'
  }

  Stage 'DefaultShell + network profile'
  New-Item -Path 'HKLM:\SOFTWARE\OpenSSH' -Force | Out-Null
  New-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell -Value $defaultShell -PropertyType String -Force | Out-Null
  Log "DefaultShell = $defaultShell"
  try {
    foreach ($p in @(Get-NetConnectionProfile -ErrorAction Stop)) {
      try {
        Set-NetConnectionProfile -InterfaceIndex $p.InterfaceIndex -NetworkCategory Private -ErrorAction Stop
        Log "network profile Private: $($p.InterfaceAlias)"
      } catch { Log "could not set Private on $($p.InterfaceAlias): $($_.Exception.Message)" }
    }
  } catch { Log "network profile lookup failed: $($_.Exception.Message)" }

  # ------------------------------------------------------------- sshd_config --
  Stage 'sshd_config'
  $cfgPath = Join-Path $env:ProgramData 'ssh\sshd_config'
  if (-not (Test-Path -LiteralPath $cfgPath)) {
    throw "no sshd_config at $cfgPath - the Preview MSI should have created it; reinstall Microsoft.OpenSSH.Preview"
  }
  $passwordAuth = if ($passwordOff) { 'no' } else { 'yes' }
  $oldLines = @(Get-Content -LiteralPath $cfgPath)
  $matchAt  = -1
  for ($i = 0; $i -lt $oldLines.Count; $i++) {
    if ($oldLines[$i] -match '^\s*Match\s+') { $matchAt = $i; break }
  }
  $head = if ($matchAt -ge 0) { @($oldLines[0..($matchAt - 1)]) } else { @($oldLines) }
  $tail = if ($matchAt -ge 0) { @($oldLines[$matchAt..($oldLines.Count - 1)]) } else { @() }
  $head = @($head | Where-Object { $_ -notmatch '^\s*(PasswordAuthentication|KbdInteractiveAuthentication|PubkeyAuthentication)\s+' })
  # drop leading blank lines (ours from a previous run) or each run adds one
  # more empty line and the file never compares equal to itself
  $headStart = 0
  while ($headStart -lt $head.Count -and [string]::IsNullOrWhiteSpace($head[$headStart])) { $headStart++ }
  if ($headStart -gt 0) {
    $head = if ($headStart -lt $head.Count) { @($head[$headStart..($head.Count - 1)]) } else { @() }
  }
  $newHead = @(
    'PubkeyAuthentication yes',
    "PasswordAuthentication $passwordAuth",
    "KbdInteractiveAuthentication $passwordAuth",
    ''
  ) + @($head)
  # user-key mode (tested setup): the administrators Match block stays commented
  $tail = @($tail | ForEach-Object {
    if ($_ -match '^\s*Match\s+') { "#$_" }
    elseif ($_ -match '^\s*AuthorizedKeysFile\s+.*administrators_authorized_keys') { "#$_" }
    else { $_ }
  })
  $newText = (($newHead + $tail) -join "`r`n") + "`r`n"
  $oldText = ($oldLines -join "`r`n") + "`r`n"
  if ($newText -ne $oldText) {
    $bak = "$cfgPath.bak-" + (Get-Date -Format 'yyyyMMddHHmmss')
    Copy-Item -LiteralPath $cfgPath -Destination $bak -Force
    Set-Content -LiteralPath $cfgPath -Value $newText -Encoding ASCII -NoNewline
    Log "sshd_config updated (backup: $bak); PasswordAuthentication=$passwordAuth KbdInteractiveAuthentication=$passwordAuth"
  } else {
    Log 'sshd_config already in the desired state'
  }

  # ------------------------------------------------------ service + firewall --
  Stage 'service + firewall'
  $svc = Get-Service sshd -ErrorAction SilentlyContinue
  if (-not $svc) { throw 'sshd service not found - the Preview MSI did not register it; reinstall it' }
  Set-Service sshd -StartupType Automatic
  Log 'sshd startup type: Automatic'

  $ruleName = if ($Port -eq 22) { 'OpenSSH-Server-In-TCP' } else { "OpenSSH-Server-In-TCP-$Port" }
  $rule = Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue
  if (-not $rule) {
    New-NetFirewallRule -Name $ruleName -DisplayName 'OpenSSH Server (sshd)' -Enabled True `
      -Direction Inbound -Protocol TCP -Action Allow -LocalPort $Port -Profile Private | Out-Null
    Log "firewall rule created: $ruleName (port $Port, Profile Private)"
  } else {
    Log "firewall rule already present: $ruleName"
  }

  Stage 'restart sshd'
  try { Restart-Service sshd -Force -ErrorAction Stop }
  catch {
    Log "Restart-Service failed ($($_.Exception.Message)); trying Start-Service"
    Start-Service sshd -ErrorAction Stop
  }
  Start-Sleep -Seconds 2
  $listen = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
  if (-not $listen) {
    $log1 = Join-Path $env:ProgramData 'ssh\sshd.log'
    if (Test-Path $log1) { Get-Content -LiteralPath $log1 -Tail 15 | ForEach-Object { Log "  sshd: $_" } }
    throw "sshd is not listening on port $Port after restart"
  }
  Log "sshd listening on port $Port"

  Stage 'effective config (sshd -T)'
  $effText = Invoke-Capture $SshdExe @('-T', '-C', "user=$UserName,host=$env:COMPUTERNAME,addr=127.0.0.1")
  $eff = @($effText -split "`r?`n" | Where-Object {
    $_ -match 'kexalgorithms|passwordauthentication|kbdinteractiveauthentication|authorizedkeysfile|pubkeyauthentication' })
  if (-not $eff) {
    Log 'WARNING sshd -T produced no readable output'
  } else {
    foreach ($l in $eff) { Log "  $($l.Trim())" }
    $kexLine = @($eff | Where-Object { $_ -match 'kexalgorithms' }) | Select-Object -First 1
    if ($kexLine -and $kexLine -notmatch 'mlkem768x25519') {
      Log 'WARNING effective kex has no mlkem768x25519-sha256 - an old sshd may be running'
    }
  }

  # ------------------------------------------------------------------ banner --
  $ips = @()
  try {
    $ips = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
      Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
      Select-Object -ExpandProperty IPAddress -Unique)
  } catch { }
  if (-not $ips) { $ips = @('<windows-ip>') }

  Write-Host ''
  Write-Host '================================================================' -ForegroundColor Cyan
  Write-Host ' READY - permanent SSH server is up' -ForegroundColor Green
  Write-Host '================================================================' -ForegroundColor Cyan
  Write-Host " address : $($ips -join ', ')  port $Port"
  Write-Host " user    : $UserName"
  Write-Host " from Linux (key login):  ssh $UserName@$($ips[0])"
  Write-Host " post-quantum check:      ssh -vv $UserName@$($ips[0]) 2>&1 | grep 'kex: algorithm'"
  Write-Host '   expect: kex: algorithm: mlkem768x25519-sha256'
  if ($keyFingerprint) { Write-Host " key     : SHA256:$keyFingerprint ($akPath)" }
  else { Write-Host ' key     : none installed (-NoKey); later: scp ~/.ssh/id_ed25519.pub <user>@<ip>:.ssh/authorized_keys' }
  if ($passwordOff) { Write-Host ' password fallback: OFF (-NoPassword)' }
  else              { Write-Host ' password fallback: ON (recovery path - after a key login works, re-run with -NoPassword to close it)' }
  Write-Host " log     : $LogFile"
  Write-Host '================================================================' -ForegroundColor Cyan
  Log 'DONE'
}
catch {
  Log "FATAL $($_.Exception.Message)"
  Write-Host "win-sshd-install failed: $($_.Exception.Message)" -ForegroundColor Red
  Write-Host "full log: $LogFile" -ForegroundColor Yellow
  exit 1
}
