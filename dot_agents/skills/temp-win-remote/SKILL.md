---
name: temp-win-remote
description: Get a temporary remote shell on any Windows machine over the LAN - win-access.ps1 for the first commands, then win-ssh.ps1 for real SSH (scp/sftp, tunnels, ~100 MB/s). Use when asked to check, fix, or run anything on a Windows machine, or when reconnecting to one. Triggers: windows box, windows pc, remote powershell, win-access, win-ssh, scp to windows, copy files to windows, check my windows machine, run on windows, fix on windows.
---

# Windows remote access: win-access, then win-ssh

Two scripts, each for a different job. Start with the first, hand over to the
second when data or a real shell is needed:

| | `win-access.ps1` | `win-ssh.ps1` |
|---|---|---|
| what | line-based TCP command channel | temporary OpenSSH server |
| cost | ~0.7 s (cmd) to ~1.9 s (PowerShell) per call, 1-5 MB/s | ~0.7 s per command, **90-100 MB/s** over scp |
| good for | bootstrapping, small queries, logs | sftp/scp, tunnels, interactive shell, many commands |
| needs | nothing installed (admin only for the firewall rule) | admin; OpenSSH binaries (built-in or the portable zip) |

Both are self-cleaning: the firewall rule goes on exit, and `win-ssh` also
removes the key line and the extracted binaries after `-LifeMinutes`.

One client at a time on `win-access`; commands are non-interactive (no TUI, no stdio).

## 1. Locate the scripts

```
~/.config/scripts/win-access.ps1                      # live copies (chezmoi apply)
~/.config/scripts/win-ssh.ps1
~/.../chezmoi/dot_config/scripts/                    # source, if not applied yet
```

## 2. Get them onto the Windows box

a. That box has chezmoi: `chezmoi apply`, then use `%USERPROFILE%\.config\scripts\`.

b. Box has internet - download straight from the repo (simplest):

   ```powershell
   $d = "$env:USERPROFILE\Desktop\wa"; New-Item -ItemType Directory $d -Force | Out-Null
   iwr https://raw.githubusercontent.com/mehdichamani/dotfiles/refs/heads/main/dot_config/scripts/win-access.ps1 -OutFile "$d\win-access.ps1"
   Unblock-File "$d\win-access.ps1"
   ```

c. No internet - serve from here. **Check the firewall first**: on this laptop
   `ufw` blocks 8099, so `python3 -m http.server 8099` looks like a dead server
   (the kernel log says `[UFW BLOCK] ... DPT=8099`). Either pick a port that is
   already allowed (`sudo ufw status`; 22456/6800/6880 are open here) or open
   8099 for the session and remove it afterwards. Ports published by Docker
   bypass ufw and confuse the diagnosis.

   ```bash
   d=$(mktemp -d); cp ~/.config/scripts/win-access.ps1 "$d/"
   python3 -m http.server 6800 --bind <linux-ip> --directory "$d"
   ```
   ```powershell
   iwr http://<linux-ip>:6800/win-access.ps1 -OutFile "$env:USERPROFILE\Desktop\win-access.ps1"
   ```

d. No route at all: paste the contents into Notepad, or copy over USB/Syncthing.

## 3. Start win-access on Windows

Elevated is preferred: it adds the inbound rule itself and removes it on exit.
Without admin it still runs, but a `Public` profile blocks the first connection.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\Desktop\wa\win-access.ps1"
# options: -Port 2222 -Timeout 300 -Life 30 -Idle 120   (random token unless -Token is given)
```

The banner prints `elevation`, `address`, `port`, `token` and the planned
`auto stop` time. The token is 8 random digits per run unless `-Token` is given;
if 2222 is busy the next free port is used. `-Life 30` makes it stop by itself
after 30 minutes - use it whenever nobody is sitting in front of the machine.

Blocked by an `AllSigned` GPO:
`powershell -Command "& {Get-Content .\win-access.ps1 -Raw | iex}"`.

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

1. Generate a one-shot key here (the private half never leaves Linux):

   ```bash
   ssh-keygen -q -t ed25519 -f /tmp/wa-session -N '' -C wa-session
   cat /tmp/wa-session.pub    # one line, copy it to the Windows box
   ```

2. Put the bundle next to each other on Windows - `win-ssh.ps1`, the public key
   saved as `session.pub`, and `OpenSSH-Win64.zip` only if the box has no
   built-in `sshd.exe` (tiny11 / stripped images do not):

   ```powershell
   $d = "$env:USERPROFILE\Desktop\wa"; New-Item -ItemType Directory $d -Force | Out-Null
   iwr https://raw.githubusercontent.com/mehdichamani/dotfiles/refs/heads/main/dot_config/scripts/win-ssh.ps1 -OutFile "$d\win-ssh.ps1"
   # session.pub: paste the single line, no wrapping
   iwr https://github.com/PowerShell/Win32-OpenSSH/releases/latest/download/OpenSSH-Win64.zip -OutFile "$d\OpenSSH-Win64.zip"
   ```

3. Run it in an **elevated console** and leave the window open:

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File "$d\win-ssh.ps1" -Port 2222 -LifeMinutes 30
   ```

   It prints `READY ip=... port=2222 user=<name>` and the command to use. The
   user must be an administrator: the key goes into
   `C:\ProgramData\ssh\administrators_authorized_keys` with the
   Administrators+SYSTEM-only ACL that admin key auth requires.

4. Use it:

   ```bash
   ssh -i /tmp/wa-session -p 2222 <user>@<ip>                    # PowerShell prompt
   scp -i /tmp/wa-session -P 2222 ./big.iso <user>@<ip>:C:/Users/<user>/
   ssh -i /tmp/wa-session -p 2222 -N -L 3389:127.0.0.1:3389 <user>@<ip>
   ```

   The OpenSSH default shell is switched to PowerShell automatically (the old
   registry value is restored on exit), so `ssh ... 'Get-Service | ft'` works
   without wrapping every call in `powershell -Command`.

5. Teardown is automatic at `-LifeMinutes`. If you need it earlier, close the
   window or `Ctrl+C`; both paths stop sshd, delete the firewall rule, remove
   the key line, restore the shell and delete the extracted binaries.

Notes that cost time if ignored:

- **Never start `win-ssh.ps1` directly inside an SSH session.** Windows OpenSSH
  puts every session in a job object and kills the whole process tree when the
  connection ends, so sshd dies with it. Start it from the machine's own console,
  or - when nobody is sitting there - through Task Scheduler, which owns the
  process instead of your session:

  ```cmd
  schtasks /create /tn wa-ssh /tr "powershell -NoProfile -ExecutionPolicy Bypass -File C:\wa\win-ssh.ps1 -Port 2222 -LifeMinutes 30" /sc once /st 00:00 /ru SYSTEM /rl highest /f
  schtasks /run /tn wa-ssh
  del /q C:\ProgramData\win-ssh.log
  type C:\ProgramData\win-ssh.log
  ```
  ```cmd
  schtasks /delete /tn wa-ssh /f
  ```

  It runs as SYSTEM, which is fine: the key still lands in
  `administrators_authorized_keys`, and the port/username are known from
  `win-access`, so the `READY` banner is only a convenience.
- The firewall rule is scoped to `LocalSubnet` on purpose. A client on another
  VLAN gets "connection timed out during banner exchange" - rerun with
  `-RemoteAddress 10.0.0.0/8` (or `Any` on a trusted network).
- Re-running is safe: a hard-killed run leaves sshd holding the port, a rule
  and a key line behind; the next start purges all three before adding its own.
- Tenant/short-lived VMs often have a wrong clock; the lifetime timer only
  decides how long the session lives, not whether keys match, so it is harmless.

## Protocol (win-access)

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
  longer `-Token` on untrusted networks, or hand over to `win-ssh`, which only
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
| ssh connects, then "timed out during banner exchange" | the inbound rule is `LocalSubnet` and the client sits in another subnet, or the rule was never created (not elevated) |
| sshd is listening but `ssh` says `Permission denied (publickey)` | key not in `administrators_authorized_keys`, wrong ACL, or the user is not an administrator |
| `win-ssh` dies when the starting connection closes | it was started inside an SSH session job; start it from the console or via `schtasks` |
| `win-ssh` says "no built-in sshd.exe ... no OpenSSH-Win64.zip" | put the zip next to the script (stripped images have no OpenSSH) |
| `scp` slower than expected | check the link (`iperf3`), not the script - 90-100 MB/s is what a 1 Gbit LAN gives |
| output cut at 400k chars | narrow it down on the Windows side (`-Tail 200`, `Select -Last 50`) |
| command timed out | raise `-Timeout`/send `TIMEOUT 900`, or split the work |

Orphaned listener (window gone, port still open):

```powershell
Get-NetTCPConnection -LocalPort 2222 -State Listen | ForEach-Object { Stop-Process -Id $_.OwningProcess -Force }
```

## Cleanup check

Both scripts clean up after themselves, but a hard kill (closed console, killed
process) skips it. Verify on Windows:

```powershell
Get-NetFirewallRule -Group wa-access,wa-ssh -ErrorAction SilentlyContinue | ft DisplayName,Enabled
Get-Content C:\ProgramData\ssh\administrators_authorized_keys -ErrorAction SilentlyContinue
Test-Path C:\ProgramData\wa-ssh, C:\ProgramData\win-ssh.log
```

A re-run of either script purges its own leftovers first. Delete copied `.ps1`
files when they were one-off.

## Alternative: permanent OpenSSH

Only when the box is admin and the shell should survive reboots:

```powershell
Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0
Set-Service sshd -StartupType Automatic; Start-Service sshd
New-NetFirewallRule -Name sshd -DisplayName 'OpenSSH Server' -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22
# key auth: append the Linux public key to
#   C:\ProgramData\ssh\administrators_authorized_keys   (admin)  |  %USERPROFILE%\.ssh\authorized_keys
```
