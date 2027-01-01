---
name: win-remote
description: Get a temporary remote shell on any Windows machine over the LAN - win-exec.ps1 for the first commands, then win-ssh-temp.ps1 for real SSH (scp/sftp, tunnels, ~100 MB/s). Use when asked to check, fix, or run anything on a Windows machine, or when reconnecting to one. Triggers: windows box, windows pc, remote powershell, win-exec, win-ssh-temp, scp to windows, copy files to windows, check my windows machine, run on windows, fix on windows.
---

# Windows remote access: win-exec, then win-ssh-temp

Two scripts, each for a different job. Start with the first, hand over to the
second when data or a real shell is needed:

| | `win-exec.ps1` | `win-ssh-temp.ps1` |
|---|---|---|
| what | line-based TCP command channel | temporary OpenSSH server |
| cost | ~0.7 s (cmd) to ~1.9 s (PowerShell) per call, 1-5 MB/s | ~0.7 s per command, **90-100 MB/s** over scp |
| good for | bootstrapping, small queries, logs | sftp/scp, tunnels, interactive shell, many commands |
| needs | nothing installed (admin only for the firewall rule) | admin; OpenSSH binaries (built-in or the portable zip) |

Both are self-cleaning: the firewall rule goes on exit, and `win-ssh-temp` also
removes the key line and the extracted binaries after `-LifeMinutes`.

One client at a time on `win-exec`; commands are non-interactive (no TUI, no stdio).

For a **permanent** server on a fresh box (survives reboots, no temp session),
use `win-sshd-install.ps1` instead - see "Permanent OpenSSH (win-sshd-install.ps1)" at the end.
Temp and permanent never run at the same time on one box; `win-sshd-install.ps1`
refuses to start while a `win-ssh-temp` temp session holds its mutex.

## 1. Locate the scripts

```
~/.config/scripts/win-exec.ps1                      # live copies (chezmoi apply)
~/.config/scripts/win-ssh-temp.ps1
~/.config/scripts/win-sshd-install.ps1                        # permanent installer
~/.config/scripts/win-sshd-install.pub                        # public key it installs
~/.../chezmoi/dot_config/scripts/                    # source, if not applied yet
```

Identical static copies are served from GitHub Pages for one-line runs:
`https://mehdichamani.github.io/dotfiles/win-exec.ps1` (same pattern for
`win-ssh-temp.ps1` and `win-sshd-install.ps1`). Keep the copies in sync with
`dot_config/scripts/` - the `dot_config` files are the source of truth.

## 2. Get them onto the Windows box

a. That box has chezmoi: `chezmoi apply`, then use `%USERPROFILE%\.config\scripts\`.

b. Box has internet - download straight from the repo (simplest):

   ```powershell
   $d = "$env:USERPROFILE\Desktop\wa"; New-Item -ItemType Directory $d -Force | Out-Null
   iwr https://raw.githubusercontent.com/mehdichamani/dotfiles/refs/heads/main/dot_config/scripts/win-exec.ps1 -OutFile "$d\win-exec.ps1"
   Unblock-File "$d\win-exec.ps1"
   ```

c. No internet - serve from here. **Check the firewall first**: on this laptop
   `ufw` blocks 8099, so `python3 -m http.server 8099` looks like a dead server
   (the kernel log says `[UFW BLOCK] ... DPT=8099`). Either pick a port that is
   already allowed (`sudo ufw status`; 22456/6800/6880 are open here) or open
   8099 for the session and remove it afterwards. Ports published by Docker
   bypass ufw and confuse the diagnosis.

   ```bash
   d=$(mktemp -d); cp ~/.config/scripts/win-exec.ps1 "$d/"
   python3 -m http.server 6800 --bind <linux-ip> --directory "$d"
   ```
   ```powershell
   iwr http://<linux-ip>:6800/win-exec.ps1 -OutFile "$env:USERPROFILE\Desktop\win-exec.ps1"
   ```

d. No route at all: paste the contents into Notepad, or copy over USB/Syncthing.

## 3. Start win-exec on Windows

Elevated is preferred: it adds the inbound rule itself and removes it on exit.
Without admin it still runs, but a `Public` profile blocks the first connection.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\Desktop\wa\win-exec.ps1"
# options: -Port 2222 -Timeout 300 -Life 30 -Idle 120   (random token unless -Token is given)
```

The banner prints `elevation`, `address`, `port`, `token` and the planned
`auto stop` time. The token is 8 random digits per run unless `-Token` is given;
if 2222 is busy the next free port is used. `-Life 30` makes it stop by itself
after 30 minutes - use it whenever nobody is sitting in front of the machine.

Blocked by an `AllSigned` GPO:
`powershell -Command "& {Get-Content .\win-exec.ps1 -Raw | iex}"`.

## 4. Drive it from Linux

Fill in host/port/token and put the command in the last argument:

```bash
python3 - <host> <port> <token> "Get-Process | Select -First 5" <<'PY'
import base64, socket, sys
h, p, t, cmd = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
s = socket.create_connection((h, p), 10); f = s.makefile("rb")
def send(x): s.sendall((x + "\n").encode())
def line():
    r = f.readline()
    if not r: sys.exit("connection closed")
    return r.decode().rstrip("\r\n")
send("AUTH " + t)
if not line().startswith("OK"): sys.exit("auth failed")
send("EXEC " + base64.b64encode(cmd.encode()).decode())
head = line().split(" ")                       # R <exit> <timedout> <chunks>
out = b"".join(base64.b64decode(line()) for _ in range(int(head[3])))
sys.stdout.write(out.decode("utf-8", "replace") + "\n")
send("QUIT"); s.close()
sys.exit(int(head[1]))
PY
echo "remote exit=$?"
```

State does not survive between connections. Put multi-step work in ONE `EXEC`
(separate statements with `;` or newlines) and use absolute paths, or send
`CWD <b64 path>` first.

Commands run in PowerShell 5.1: `Get-*` cmdlets, `.exe` with arguments,
`Get-Content`/`Select-String` for logs, `-Encoding utf8` when writing files.
Avoid anything interactive (`Read-Host`, `diskpart`, installers with UI).

## 5. Hand over to real SSH (files, tunnels, long sessions)

Do this as soon as you need more than a few hundred KB, `scp`, `rsync`-style
transfers, port forwarding, or a shell that keeps state. On a 1 Gbit LAN the
same 128 MiB file took **1.4 s over scp** versus minutes over the base64 channel.

1. Default: no key transport at all. With no `-PubKey` and no `session.pub`,
   the script downloads the repo main public key (`win-sshd-install.pub`),
   verifies the fingerprint pinned in it, and installs it temporarily
   (same user `.ssh\authorized_keys` model as the permanent installer).
   One line from an admin console: `irm https://mehdichamani.github.io/dotfiles/win-ssh-temp.ps1 | iex`
   (default port **2233** - `win-exec` keeps 2222).

   Only for a borrowed/foreign box (a hard-killed run would leave the main
   key line behind there), generate a one-shot key here instead (the private
   half never leaves Linux) and pass it via `-PubKey` or `session.pub`:

   ```bash
   ssh-keygen -q -t ed25519 -f /tmp/wa-session -N '' -C wa-session
   cat /tmp/wa-session.pub    # one line, copy it to the Windows box
   ```

2. Put the bundle next to each other on Windows - `win-ssh-temp.ps1`, an
   optional one-shot public key saved as `session.pub`, and `OpenSSH-Win64.zip`
   only if the box has no built-in `sshd.exe` (tiny11 / stripped images do not):

   ```powershell
   $d = "$env:USERPROFILE\Desktop\wa"; New-Item -ItemType Directory $d -Force | Out-Null
   iwr https://raw.githubusercontent.com/mehdichamani/dotfiles/refs/heads/main/dot_config/scripts/win-ssh-temp.ps1 -OutFile "$d\win-ssh-temp.ps1"
   # session.pub (optional, one-shot key only): paste the single line, no wrapping
   iwr https://github.com/PowerShell/Win32-OpenSSH/releases/latest/download/OpenSSH-Win64.zip -OutFile "$d\OpenSSH-Win64.zip"
   ```

3. Run it in an **elevated console** and leave the window open:

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File "$d\win-ssh-temp.ps1" -Port 2233 -LifeMinutes 30
   ```

   It prints `READY ip=... port=2233 user=<name>`, the host-key fingerprint
   and a ready-to-paste one-line `ssh` command (temp session: no stored
   host entry needed). The user must be an administrator: the
   key goes into the logged-in user's `.ssh\authorized_keys` with the
   SYSTEM+user-only ACL (same model as `win-sshd-install`;
   `administrators_authorized_keys` is never used, and any legacy
   `wa-session` line there is cleaned on start).

4. Use it:

   ```bash
   ssh -p 2233 <user>@<ip>                    # repo key (default), PowerShell prompt
   ssh -i /tmp/wa-session -p 2233 <user>@<ip>   # only with a -PubKey one-shot key
   scp -P 2233 ./big.iso <user>@<ip>:C:/Users/<user>/
   ssh -p 2233 -N -L 3389:127.0.0.1:3389 <user>@<ip>
   ```

   The OpenSSH default shell is switched to PowerShell automatically (the old
   registry value is restored on exit), so `ssh ... 'Get-Service | ft'` works
   without wrapping every call in `powershell -Command`.

5. Teardown is automatic at `-LifeMinutes`. If you need it earlier, close the
   window or `Ctrl+C`; both paths stop sshd, delete the firewall rule, remove
   the key line, restore the shell and delete the extracted binaries.

Notes that cost time if ignored:

- **Never start `win-ssh-temp.ps1` directly inside an SSH session.** Windows OpenSSH
  puts every session in a job object and kills the whole process tree when the
  connection ends, so sshd dies with it. Start it from the machine's own console,
  or - when nobody is sitting there - through Task Scheduler, which owns the
  process instead of your session:

  ```cmd
  schtasks /create /tn wa-ssh /tr "powershell -NoProfile -ExecutionPolicy Bypass -File C:\wa\win-ssh-temp.ps1 -Port 2233 -LifeMinutes 30" /sc once /st 00:00 /ru SYSTEM /rl highest /f
  schtasks /run /tn wa-ssh
  del /q C:\ProgramData\win-ssh.log
  type C:\ProgramData\win-ssh.log
  ```
  ```cmd
  schtasks /delete /tn wa-ssh /f
  ```

  It runs as SYSTEM, which is fine: the key still lands in the target
  user's `.ssh\authorized_keys`, and the port/username are known from
  `win-exec`, so the `READY` banner is only a convenience.
- The firewall rule defaults to `-RemoteAddress Any` on purpose: behind
  NAT/port-forwards (dockur/QEMU rigs, VPNs) the source is never the guest's
  LocalSubnet, and a LocalSubnet-scoped rule silently drops the SYN
  ("connection timed out during banner exchange"). Key-only auth plus the
  short lifetime is the boundary; pass `-RemoteAddress LocalSubnet` only
  on a trusted LAN where the client really is same-subnet.
- Re-running is safe: a hard-killed run leaves sshd holding the port, a rule
  and a key line behind; the next start purges all three before adding its own.
- Tenant/short-lived VMs often have a wrong clock; the lifetime timer only
  decides how long the session lives, not whether keys match, so it is harmless.

## Protocol (win-exec)

```
client: AUTH <token>                server: OK <host> <os>   |  DENY
client: EXEC <b64 utf8 script>      server: R <exit> <timedout0|1> <nchunks>
                                    then n lines of b64 (6000-byte pieces, UTF-8)
client: TIMEOUT <seconds>           server: T <seconds>        (raise the per-command limit)
client: CWD <b64 path> / PWD        server: D <b64 path>   (E <b64 msg> on error)
client: PING -> PONG                client: QUIT -> BYE
```

stdout and stderr are merged; the exit code is the child's `$LASTEXITCODE` (or 1
on a terminating error, -1 when killed by the timeout).

## Limits

- 400 000 chars per response (truncated with a marker) - filter on the Windows side.
- 300 s per command by default (`-Timeout`, or `TIMEOUT <sec>` per connection);
  overrun kills the child.
- 120 s idle per connection (`-Idle`): a client that connects and goes silent
  no longer holds the only slot forever.
- `-Life <minutes>` closes the listener by itself; `0` means until `Ctrl+C`.
- Plaintext on the LAN, the 8-digit token is the only auth, and 8 digits is
  bruteforceable by a determined LAN peer - stop the listener when done, pass a
  longer `-Token` on untrusted networks, or hand over to `win-ssh-temp`, which only
  accepts key authentication.

## Troubleshooting

| symptom | cause / fix |
|---|---|
| `ping` fails but TCP connects | Win firewall drops ICMP by default - harmless |
| connection refused / hangs, no reply | firewall: rerun elevated, allow `powershell.exe`, or set the profile to Private |
| `auth failed` | wrong token (regenerated per run - re-read the banner) |
| second client hangs while the first is idle | fixed by `-Idle`; a silent client is dropped after 120 s |
| `connection closed` right away | server window was closed; restart it |
| `iwr` from Linux port:8099 never connects | `ufw` drop, not a Windows problem - `sudo ufw status`, use an allowed port |
| ssh connects, then "timed out during banner exchange" | a leftover LocalSubnet-scoped rule from an older run is dropping the NAT source, or the rule was never created (not elevated) - re-run with default `Any` |
| sshd is listening but `ssh` says `Permission denied (publickey)` | key not in the user's `.ssh\authorized_keys`, wrong ACL, or the user is not an administrator |
| `win-ssh-temp` dies when the starting connection closes | it was started inside an SSH session job; start it from the console or via `schtasks` |
| `win-ssh-temp` says "no built-in sshd.exe ... no OpenSSH-Win64.zip" | put the zip next to the script (stripped images have no OpenSSH) |
| `scp` slower than expected | check the link (`iperf3`), not the script - 90-100 MB/s is what a 1 Gbit LAN gives |
| output cut at 400k chars | narrow it down on the Windows side (`-Tail 200`, `Select -Last 50`) |
| command timed out | raise `-Timeout`/send `TIMEOUT 900`, or split the work |

Orphaned listener (window gone, port still open):

```powershell
foreach ($p in 2222, 2233) { Get-NetTCPConnection -LocalPort $p -State Listen -ErrorAction SilentlyContinue | ForEach-Object { Stop-Process -Id $_.OwningProcess -Force } }
```

## Cleanup check

Both scripts clean up after themselves, but a hard kill (closed console, killed
process) skips it. Verify on Windows:

```powershell
Get-NetFirewallRule -Group win-exec,wa-ssh -ErrorAction SilentlyContinue | ft DisplayName,Enabled
Get-Content "$env:USERPROFILE\.ssh\authorized_keys" -ErrorAction SilentlyContinue | Select-String wa-session
Test-Path C:\ProgramData\wa-ssh, C:\ProgramData\win-ssh.log
```

A re-run of either script purges its own leftovers first. Delete copied `.ps1`
files when they were one-off.

## Permanent OpenSSH (win-sshd-install.ps1)

For a fresh Windows box with **no access channel yet** - the operator at the
console only types (or copies from the browser) one short line; no key is
typed or pasted, and there is no RDP/shell to ride in on:

```powershell
irm https://mehdichamani.github.io/dotfiles/win-sshd-install.ps1 | iex
```

The script self-elevates via UAC (click Yes), then installs and verifies
everything itself, idempotently:

- removes the built-in OpenSSH capabilities and installs
  `Microsoft.OpenSSH.Preview` 10.4 via winget or a local MSI
  (`-OpenSshMsiPath C:\wa\OpenSSH-Win64-v10.4.0.0.msi`) (ML-KEM PQ kex; the
  built-in capability is 8/9 and has none - do **not** use `Add-WindowsCapability`)
- installs the latest PowerShell 7 LTS MSI (resolved from GitHub releases,
  downloaded in parallel with winget, or pass `-PwshMsiPath` for a local MSI)
  and sets it as `HKLM\SOFTWARE\OpenSSH\DefaultShell`
- downloads `win-sshd-install.pub` from this repo, checks its SHA256 fingerprint
  against the pin inside the script (mismatch = abort), and installs it into
  the logged-in user's `.ssh\authorized_keys` (SYSTEM+user ACL). The file is
  a **public** key - publishing it is safe; the private key never leaves
  Linux. Deleting it from GitHub does not revoke installed copies
- `sshd_config`: global password auth on by default (recovery path), the
  `Match administrators` block commented out so the user's own
  `authorized_keys` is read; `-NoPassword` turns both password methods off
  (`-OnlyKey` is a kept alias), `-NoKey` installs no key, `-PubKey "<key line>"`
  installs a literal key, `-PubKeyFile` uses a local key file instead
- service `Automatic`, Private-profile firewall rule for port 22, one
  restart, `sshd -T` check, then a READY banner with address/user/port -
  have the operator read those numbers back over your normal channel

Verify from Linux: `ssh <user>@<ip>` (key auth, no password prompt) and
`ssh -vv <user>@<ip> 2>&1 | grep 'kex: algorithm'` →
`mlkem768x25519-sha256`. Log on Windows: `C:\ProgramData\win-sshd.log`.

Two-stage fallback - only if the one-liner misbehaves on that box (UAC
relaunch from a scriptblock, no `$PSScriptRoot`, opaque errors). Stage 1
fetches the files (no admin), stage 2 runs the file elevated:

```powershell
# stage 1, any PowerShell window:
$d = 'C:\wa'; New-Item -ItemType Directory $d -Force | Out-Null
iwr https://raw.githubusercontent.com/mehdichamani/dotfiles/refs/heads/main/dot_config/scripts/win-sshd-install.ps1 -OutFile "$d\win-sshd-install.ps1"
Unblock-File "$d\win-sshd-install.ps1"
# stage 2, admin terminal (same default behaviour; the script also self-elevates from here):
powershell -NoProfile -ExecutionPolicy Bypass -File C:\wa\win-sshd-install.ps1
# or with flags: local MSIs, literal key, password login off
powershell -NoProfile -ExecutionPolicy Bypass -File C:\wa\win-sshd-install.ps1 `
  -OpenSshMsiPath C:\wa\OpenSSH-Win64-v10.4.0.0.msi `
  -PwshMsiPath C:\wa\PowerShell-7.6.11-win-x64.msi `
  -PubKey "ssh-ed25519 AAAA... you@host" -NoPassword
```
