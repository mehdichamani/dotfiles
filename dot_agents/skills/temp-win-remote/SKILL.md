---
name: temp-win-remote
description: Get a temporary remote PowerShell on any Windows machine over the LAN with win-access.ps1, then run commands on that box. Use when asked to check, fix, or run anything on a Windows machine, or when reconnecting to one. Triggers: windows box, windows pc, remote powershell, win-access, check my windows machine, run on windows, fix on windows.
---

# Windows remote shell (win-access)

Temporary command access to a Windows machine on the same network. Works on any
Windows 10/11 box, no per-machine setup:

- `win-access.ps1` - single-file PowerShell TCP listener that runs each request as
  a child PowerShell. No service, no install, no OpenSSH; admin is only used to
  open/remove one firewall rule for the port.
- The Linux side is a handful of lines of Python against the line protocol below -
  nothing to install (stdlib only). Both sides exchange base64 so non-ASCII
  (Persian) text survives.

One client at a time, non-interactive commands (no TUI, no stdin).

## 1. Locate the script

```
~/.config/scripts/win-access.ps1                      # live copy (chezmoi apply)
~/.../chezmoi/dot_config/scripts/win-access.ps1       # source, if not applied yet
```

## 2. Get it onto the Windows box

a. That box has chezmoi: run `chezmoi apply` there and use
   `%USERPROFILE%\.config\scripts\win-access.ps1`.
b. Serve it from here (pick the Linux IP that is on the Windows box's subnet):

   ```bash
   d=$(mktemp -d); cp ~/.config/scripts/win-access.ps1 "$d/"
   python3 -m http.server 8099 --bind <linux-ip> --directory "$d"
   ```

   ```powershell
   iwr http://<linux-ip>:8099/win-access.ps1 -OutFile "$env:USERPROFILE\Desktop\win-access.ps1"
   ```

c. No route: paste the file contents into Notepad, save as `win-access.ps1`,
   or copy over USB / Syncthing.

## 3. Run it on Windows

Elevated PowerShell is preferred - it adds the inbound rule itself and removes it
on exit. Without admin it still runs, but on a `Public` network profile the first
connection is blocked by the firewall.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\Desktop\win-access.ps1"
# options: -Port 2222 -Token 12345678 -Timeout 300
```

The banner prints `address`, `port` and `token`. The token is 8 digits, generated
per run unless `-Token` is given; if 2222 is taken the next free port is used.

Blocked by an `AllSigned` GPO:
`powershell -Command "& {Get-Content .\win-access.ps1 -Raw | iex}"`.

## 4. Connect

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
`CWD <b64 path>` first to change the working directory of later commands in the
same connection.

Commands are evaluated by PowerShell 5.1: `Get-*` cmdlets, `.exe` with arguments,
`Get-Content`/`Select-String` for logs, `-Encoding utf8` when writing files.
Avoid anything interactive (`Read-Host`, `diskpart`, installers with UI) - pass
non-interactive flags instead.

## Protocol

```
client: AUTH <token>                server: OK <host> <os>   |  DENY
client: EXEC <b64 utf8 script>      server: R <exit> <timedout0|1> <nchunks>
                                    then n lines of b64 (6000-byte pieces, UTF-8)
client: CWD <b64 path> / PWD        server: D <b64 path>   (E <b64 msg> on error)
client: PING -> PONG                client: QUIT -> BYE
```

stdout and stderr are merged; the exit code is the child's `$LASTEXITCODE` (or 1
on a terminating error, -1 when killed by the timeout).

## Limits

- 400 000 chars per response (truncated with a marker) - filter on the Windows side.
- 300 s per command by default (`-Timeout` on the server); overrun kills the child.
- Sequential: a second client waits until the first disconnects.
- Plaintext on the LAN, the 8-digit token is the only auth, and 8 digits is
  bruteforceable by a determined LAN peer - stop the listener as soon as you are
  done, or pass a longer `-Token` on networks you do not trust.

## Troubleshooting

| symptom | cause / fix |
|---|---|
| `ping` fails but TCP connects | Win firewall drops ICMP by default - harmless |
| connection refused / hangs, no reply | firewall: rerun elevated, allow `powershell.exe`, or set the network profile to Private |
| `auth failed` | wrong token (8 digits, generated per run - re-read the banner) |
| `connection closed` right away | server window was closed; restart it |
| `need AUTH <token>` | something else owns that port (`Get-NetTCPConnection -LocalPort 2222`) |
| Defender flags/deletes the file | a script that listens and executes commands looks like a backdoor; allow it or add an exclusion |
| output cut at 400k chars | narrow it down on the Windows side (`-Tail 200`, `Select -Last 50`) |
| command timed out | raise `-Timeout`, or split the work into smaller commands |

Orphaned listener (window gone, port still open):

```powershell
Get-NetTCPConnection -LocalPort 2222 -State Listen | ForEach-Object { Stop-Process -Id $_.OwningProcess -Force }
```

## Cleanup

`Ctrl+C` in the Windows window: listener stops, the `win-access-temp-<port>`
firewall rule is removed. Delete the `.ps1` from the desktop if it was a one-off copy.

## Alternative: real OpenSSH (persistent, interactive)

Only when the box is admin and a permanent shell is wanted:

```powershell
Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0
Set-Service sshd -StartupType Automatic; Start-Service sshd
New-NetFirewallRule -Name sshd -DisplayName 'OpenSSH Server' -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22
# key auth instead of a password: append the Linux public key to
#   C:\ProgramData\ssh\administrators_authorized_keys   (admin)  |  %USERPROFILE%\.ssh\authorized_keys
```
