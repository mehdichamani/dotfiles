#!/usr/bin/env python3
"""RDP launcher for WinApps VMs.

Prefers Remmina with a per-VM profile generated from the portable template in
``remmina/winapps.remmina.template`` (fullscreen, LAN quality, keyboard grab)
and falls back to FreeRDP when Remmina is not available.

Machine-specific data (VM IP/port, username, password, backend choice) is
supplied by the callers at launch time and never stored in the repository.
The generated profiles live under ``~/.local/state/winapps/remmina``; passwords
are kept in the desktop keyring under Remmina's own secret schema.
"""

from __future__ import annotations

import argparse
import ipaddress
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent
if str(BASE_DIR) not in sys.path:
    sys.path.insert(0, str(BASE_DIR))

import winapps_backend as wb  # noqa: E402

TEMPLATE_PATH = BASE_DIR / "remmina" / "winapps.remmina.template"
QUALITY_PREF_KEY = "rdp_quality_9"
QUALITY_PREF_VALUE = "180"

# which -> (profile stem, Remmina display name, Remmina log name, FreeRDP log name)
PROFILE_INFO = {
    "main": ("winapps-main", "WinApps", "remmina.log", "xfreerdp.log"),
    "temp": ("winapps-temp", "WinAppsTemp", "remmina-temp.log", "xfreerdp-temp.log"),
}


def temp_shared_dir(env=None) -> Path:
    environment = wb.load_env() if env is None else env
    home = Path(environment.get("HOME") or Path.home()).expanduser()
    override = (environment.get("WINAPPS_TEMP_SHARED_DIR") or "").strip()
    return Path(override).expanduser() if override else home / "WinAppsTemp-Shared"


def ensure_shared_dirs(which: str, env=None):
    """Create WinAppsTemp-Shared for the disposable VM; never create external paths."""
    if which != "temp":
        return
    environment = wb.load_env() if env is None else env
    try:
        temp_shared_dir(environment).mkdir(parents=True, exist_ok=True)
    except OSError:
        pass


def shared_drives(which: str, env=None):
    """Host folders redirected into the RDP session as \\\\tsclient\\<name>.

    Both Docker and Proxmox use the same client-side RDP drive redirection, so
    the guest needs no compose bind mount or VM mount. Missing folders (for
    example an unplugged external disk) are skipped instead of failing startup.
    """
    if which not in PROFILE_INFO:
        raise ValueError(f"unknown WinApps RDP profile: {which}")
    environment = wb.load_env() if env is None else env
    home = Path(environment.get("HOME") or Path.home()).expanduser()
    programs = (environment.get("WINAPPS_PROGRAMS_DIR") or "").strip()
    if which == "main":
        entries = [("Home", home), ("Programs", programs)]
    else:
        entries = [("WinAppsTempShared", temp_shared_dir(environment)), ("Programs", programs)]
    drives = []
    for name, value in entries:
        if not value:
            continue
        path = Path(value).expanduser()
        if not path.is_dir():
            continue
        try:
            path = path.resolve()
        except OSError:
            pass
        drives.append((name, str(path)))
    return drives


def remmina_drive_value(which: str, env=None) -> str:
    return ";".join(f"{name},{path}" for name, path in shared_drives(which, env))


def state_dir() -> Path:
    base = os.environ.get("XDG_STATE_HOME")
    if base:
        return Path(base).expanduser() / "winapps"
    return Path.home() / ".local" / "state" / "winapps"


def profile_dir(env=None) -> Path:
    environment = wb.load_env() if env is None else env
    override = environment.get("WINAPPS_RDP_PROFILE_DIR")
    if override:
        return Path(override).expanduser()
    return state_dir() / "remmina"


def remmina_pref_file(env=None) -> Path:
    environment = wb.load_env() if env is None else env
    override = environment.get("WINAPPS_REMMINA_PREF")
    if override:
        return Path(override).expanduser()
    cfg = os.environ.get("XDG_CONFIG_HOME")
    base = Path(cfg).expanduser() if cfg else Path.home() / ".config"
    return base / "remmina" / "remmina.pref"


def profile_path(which: str, env=None, profile_dir_path=None) -> Path:
    if which not in PROFILE_INFO:
        raise ValueError(f"unknown WinApps RDP profile: {which}")
    directory = Path(profile_dir_path).expanduser() if profile_dir_path else profile_dir(env)
    return (directory / f"{PROFILE_INFO[which][0]}.remmina").resolve()


def format_server(host: str, port: int = 3389) -> str:
    host = str(host).strip()
    if ":" in host and not host.startswith("["):
        host = f"[{host}]"
    port = int(port or 3389)
    if port != 3389:
        return f"{host}:{port}"
    return host


def parse_server(value: str) -> tuple[str, int]:
    value = str(value).strip()
    if value.startswith("["):
        host, sep, rest = value[1:].partition("]")
        if sep and rest.startswith(":") and rest[1:].isdigit():
            return host, int(rest[1:])
        return host, 3389
    if value.count(":") == 1:
        host, port_text = value.rsplit(":", 1)
        if port_text.isdigit():
            return host, int(port_text)
    return value, 3389


def read_profile_server(which: str, env=None, profile_dir_path=None) -> tuple[str, int] | None:
    try:
        lines = profile_path(which, env=env, profile_dir_path=profile_dir_path).read_text(
            encoding="utf-8"
        ).splitlines()
    except OSError:
        return None
    for line in lines:
        if line.startswith("server="):
            value = line.split("=", 1)[1].strip()
            if value:
                return parse_server(value)
    return None


def render_profile(
    name: str,
    server: str,
    username: str,
    template_path: Path = TEMPLATE_PATH,
    drive: str = "",
) -> str:
    template = Path(template_path).read_text(encoding="utf-8")
    replacements = {
        "{{name}}": str(name),
        "{{server}}": str(server),
        "{{username}}": str(username),
        "{{drive}}": str(drive),
    }
    for placeholder, value in replacements.items():
        template = template.replace(placeholder, value)
    if "{{" in template:
        raise ValueError("unresolved placeholder in Remmina profile template")
    if not template.endswith("\n"):
        template += "\n"
    return template


def write_profile(which: str, host: str, port: int, username: str, env=None, profile_dir_path=None) -> Path:
    if which not in PROFILE_INFO:
        raise ValueError(f"unknown WinApps RDP profile: {which}")
    environment = wb.load_env() if env is None else env
    stem, display_name, _, _ = PROFILE_INFO[which]
    ensure_shared_dirs(which, environment)
    directory = Path(profile_dir_path).expanduser() if profile_dir_path else profile_dir(environment)
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    try:
        os.chmod(directory, 0o700)
    except OSError:
        pass
    path = (directory / f"{stem}.remmina").resolve()
    content = render_profile(
        display_name,
        format_server(host, port),
        username,
        drive=remmina_drive_value(which, environment),
    )
    fd, tmp_name = tempfile.mkstemp(prefix=f".{stem}.", suffix=".tmp", dir=directory)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(content)
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise
    os.chmod(path, 0o600)
    return path


def ensure_remmina_quality_pref(pref_file=None, env=None, key: str = QUALITY_PREF_KEY, value: str = QUALITY_PREF_VALUE) -> Path:
    """Ensure Remmina's 'Best' quality preset enables desktop composition.

    Remmina stores the quality bitmask globally (``rdp_quality_<N>``); only
    profiles with ``quality=N`` read it. The WinApps profile uses N=9, so the
    other connections keep their own presets.
    """
    path = Path(pref_file).expanduser() if pref_file else remmina_pref_file(env)
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except FileNotFoundError:
        lines = []

    section = None
    section_index = None
    key_index = None
    for index, line in enumerate(lines):
        stripped = line.strip()
        if stripped.startswith("[") and stripped.endswith("]"):
            section = stripped[1:-1].strip()
            if section == "remmina_pref" and section_index is None:
                section_index = index
            continue
        if section == "remmina_pref" and stripped.startswith(key + "="):
            key_index = index
            break

    desired = f"{key}={value}"
    changed = False
    if key_index is not None:
        if lines[key_index] != desired:
            lines[key_index] = desired
            changed = True
    elif section_index is not None:
        lines.insert(section_index + 1, desired)
        changed = True
    else:
        if lines and lines[-1] != "":
            lines.append("")
        lines.extend(["[remmina_pref]", desired])
        changed = True

    if not changed and path.exists():
        return path

    path.parent.mkdir(parents=True, exist_ok=True)
    mode = 0o600
    if path.exists():
        try:
            mode = path.stat().st_mode & 0o777
        except OSError:
            pass
    fd, tmp_name = tempfile.mkstemp(prefix=".remmina-pref.", suffix=".tmp", dir=path.parent)
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write("\n".join(lines) + "\n")
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise
    return path


def choose_client(env=None, client=None, which_fn=shutil.which):
    environment = wb.load_env() if env is None else env
    requested = (client or environment.get("WINAPPS_RDP_CLIENT") or "auto").strip().lower()
    remmina_bin = which_fn("remmina")
    freerdp_bin = which_fn("xfreerdp3") or which_fn("xfreerdp")

    if requested == "remmina":
        return "remmina" if remmina_bin else None
    if requested == "freerdp":
        return "freerdp" if freerdp_bin else None
    # auto (and unknown values) prefer Remmina, then FreeRDP.
    if remmina_bin:
        return "remmina"
    if freerdp_bin:
        return "freerdp"
    return None


def _normalize_address(value: str) -> str:
    text = str(value).strip().strip("[]")
    try:
        address = ipaddress.ip_address(text)
    except ValueError:
        return text
    if isinstance(address, ipaddress.IPv6Address) and address.ipv4_mapped:
        address = address.ipv4_mapped
    return str(address)


def _target_addresses(host: str) -> set[str]:
    text = str(host).strip().strip("[]")
    try:
        ipaddress.ip_address(text)
        return {_normalize_address(text)}
    except ValueError:
        pass
    try:
        infos = socket.getaddrinfo(text, None, type=socket.SOCK_STREAM)
    except OSError:
        return set()
    return {_normalize_address(info[4][0]) for info in infos if info[4]}


def _decode_proc_ip(hex_addr: str, ipv6: bool = False) -> str:
    raw = bytes.fromhex(hex_addr)
    if not ipv6:
        return str(ipaddress.IPv4Address(raw[::-1]))
    fixed = b"".join(raw[i:i + 4][::-1] for i in range(0, 16, 4))
    return _normalize_address(str(ipaddress.IPv6Address(fixed)))


def _socket_inodes_for_pid(pid: int, proc_dir="/proc") -> set[str]:
    inodes: set[str] = set()
    fd_dir = Path(proc_dir) / str(pid) / "fd"
    try:
        entries = list(fd_dir.iterdir())
    except OSError:
        return inodes
    for entry in entries:
        try:
            target = os.readlink(entry)
        except OSError:
            continue
        if target.startswith("socket:[") and target.endswith("]"):
            inodes.add(target[8:-1])
    return inodes


def has_established_connection(
    pid: int, host: str, port: int, proc_dir="/proc"
) -> bool:
    """True when ``pid`` owns an ESTABLISHED socket to ``host:port``."""
    inodes = _socket_inodes_for_pid(pid, proc_dir=proc_dir)
    if not inodes:
        return False
    targets = _target_addresses(host)
    if not targets:
        return False
    for name, is_v6 in (("tcp", False), ("tcp6", True)):
        path = Path(proc_dir) / str(pid) / "net" / name
        try:
            lines = path.read_text().splitlines()[1:]
        except OSError:
            continue
        for line in lines:
            fields = line.split()
            if len(fields) < 10 or fields[3] != "01":
                continue
            if fields[9] not in inodes:
                continue
            try:
                rem_addr, rem_port = fields[2].split(":")
                if int(rem_port, 16) != int(port):
                    continue
                if _decode_proc_ip(rem_addr, is_v6) in targets:
                    return True
            except (ValueError, IndexError):
                continue
    return False


def find_remmina_window(which: str, clients) -> dict | None:
    if which not in PROFILE_INFO:
        return None
    display_name = PROFILE_INFO[which][1]
    candidates = []
    for client in clients or []:
        if not isinstance(client, dict):
            continue
        if str(client.get("class", "")).lower() != "org.remmina.remmina":
            continue
        if client.get("title") != display_name:
            continue
        if client.get("mapped") is False or client.get("hidden") is True:
            continue
        try:
            pid = int(client.get("pid"))
        except (TypeError, ValueError):
            continue
        address = client.get("address")
        if pid <= 0 or not address:
            continue
        candidates.append((client.get("focusHistoryID", 1 << 30), address, pid))
    if not candidates:
        return None
    candidates.sort(key=lambda item: item[0])
    _, address, pid = candidates[0]
    return {"address": address, "pid": pid}


def _get_hyprctl_clients(hyprctl: str):
    try:
        result = subprocess.run(
            [hyprctl, "clients", "-j"],
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if result.returncode != 0:
        return None
    try:
        return json.loads(result.stdout)
    except (TypeError, ValueError):
        return None


def _focus_hyprland_address(hyprctl: str, address: str) -> bool:
    # Hyprland 0.57+ uses Lua dispatchers (hl.dsp.focus); older releases use
    # the string dispatcher `focuswindow`. Try the new form first, then fall
    # back for portability.
    window_arg = json.dumps(f"address:{address}")
    commands = (
        [hyprctl, "dispatch", f"hl.dsp.focus({{ window = {window_arg} }})"],
        [hyprctl, "dispatch", "focuswindow", f"address:{address}"],
    )
    for command in commands:
        try:
            result = subprocess.run(
                command,
                capture_output=True,
                text=True,
                timeout=3,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired):
            continue
        if result.returncode != 0:
            continue
        output = f"{result.stdout or ''} {result.stderr or ''}".lower()
        if "no such" not in output and "invalid" not in output:
            return True
    return False


def focus_existing_session(
    which: str,
    env=None,
    *,
    profile_dir_path=None,
    proc_dir="/proc",
    which_fn=shutil.which,
) -> bool:
    """Focus an already connected Remmina window for ``which``.

    Requires both an ESTABLISHED connection from the window's Remmina process
    to the saved profile target and a matching Hyprland window. Returns True
    only after the focus dispatch succeeded.
    """
    if which not in PROFILE_INFO:
        return False
    target = read_profile_server(which, env=env, profile_dir_path=profile_dir_path)
    if target is None:
        return False
    hyprctl = which_fn("hyprctl")
    if not hyprctl:
        return False
    window = find_remmina_window(which, _get_hyprctl_clients(hyprctl))
    if window is None:
        return False
    host, port = target
    if not has_established_connection(window["pid"], host, port, proc_dir=proc_dir):
        return False
    return _focus_hyprland_address(hyprctl, window["address"])


def store_remmina_password(profile_path: Path, password: str, display_name: str):
    """Store the VM password for Remmina; never puts it in process argv."""
    if not password:
        return None
    profile_str = str(Path(profile_path).resolve())

    secret_tool = shutil.which("secret-tool")
    if secret_tool:
        lookup_attrs = [
            "xdg:schema", "org.remmina.Password",
            "filename", profile_str,
            "key", "password",
        ]
        try:
            lookup = subprocess.run(
                [secret_tool, "lookup", *lookup_attrs],
                text=True,
                capture_output=True,
                timeout=5,
                check=False,
            )
            if lookup.returncode == 0 and lookup.stdout.rstrip("\r\n") == password:
                return "secret-tool"
        except (OSError, subprocess.TimeoutExpired):
            pass
        try:
            res = subprocess.run(
                [
                    secret_tool, "store",
                    "--label", f"Remmina: {display_name} - password",
                    *lookup_attrs,
                ],
                input=password,
                text=True,
                capture_output=True,
                timeout=15,
                check=False,
            )
            if res.returncode == 0:
                return "secret-tool"
        except (OSError, subprocess.TimeoutExpired):
            pass

    remmina = shutil.which("remmina")
    if remmina:
        try:
            res = subprocess.run(
                [remmina, "--update-profile", profile_str, "--set-option", "password"],
                input=password + "\n",
                text=True,
                capture_output=True,
                timeout=15,
                check=False,
            )
            if res.returncode == 0:
                return "remmina-update-profile"
        except (OSError, subprocess.TimeoutExpired):
            pass
    return None


def launch_remmina(profile_path: Path, log_path: Path):
    remmina = shutil.which("remmina")
    if not remmina:
        return 1, None
    log_path.parent.mkdir(parents=True, exist_ok=True)
    # Avoid a long Kerberos KDC lookup when the host has an unrelated
    # /etc/krb5.conf realm; NLA falls back to NTLM for local Windows VMs.
    env = os.environ.copy()
    env.setdefault("KRB5_CONFIG", "/dev/null")
    with open(log_path, "ab") as log:
        proc = subprocess.Popen(
            [remmina, "-c", str(profile_path)],
            stdin=subprocess.DEVNULL,
            stdout=log,
            stderr=log,
            start_new_session=True,
            env=env,
        )
    return 0, proc.pid


def launch_freerdp(
    which: str,
    host: str,
    port: int,
    username: str,
    password: str,
    log_path: Path,
    env=None,
):
    rdp_bin = shutil.which("xfreerdp3") or shutil.which("xfreerdp")
    if not rdp_bin:
        return 1, None
    if which not in PROFILE_INFO:
        raise ValueError(f"unknown WinApps RDP profile: {which}")
    environment = wb.load_env() if env is None else env
    ensure_shared_dirs(which, environment)
    args = [
        rdp_bin,
        f"/v:{format_server(host, port)}",
        f"/u:{username}",
        "/sec:nla",
        "/cert:ignore",
        "/dynamic-resolution",
        "/sound",
        "/microphone",
        "+clipboard",
    ]
    for name, path in shared_drives(which, environment):
        args.append(f"/drive:{name},{path}")
    log_path.parent.mkdir(parents=True, exist_ok=True)
    rc, help_out, help_err = wb.run([rdp_bin, "/help"], timeout=8)
    supports_stdin = "from-stdin" in (help_out + help_err)
    with open(log_path, "ab") as log:
        if supports_stdin:
            args.append("/from-stdin:force")
            proc = subprocess.Popen(
                args,
                stdin=subprocess.PIPE,
                stdout=log,
                stderr=log,
                start_new_session=True,
            )
            try:
                proc.stdin.write((password + "\n").encode())
                proc.stdin.close()
            except OSError:
                pass
        else:
            args.append(f"/p:{password}")
            proc = subprocess.Popen(
                args,
                stdin=subprocess.DEVNULL,
                stdout=log,
                stderr=log,
                start_new_session=True,
            )
    return 0, proc.pid


def launch_rdp(
    which: str,
    host: str,
    port: int = 3389,
    username: str = "",
    password: str = "",
    env=None,
    client=None,
    label: str | None = None,
    info=print,
    warn=print,
    error=print,
    *,
    profile_dir_path=None,
    pref_file=None,
):
    environment = wb.load_env() if env is None else env
    selected = choose_client(environment, client)
    target_label = label or ("Windows VM" if which == "main" else "Disposable Windows VM")
    server = format_server(host, port)

    if selected is None:
        requested = (client or environment.get("WINAPPS_RDP_CLIENT") or "auto").strip().lower()
        if requested == "remmina":
            error("WINAPPS_RDP_CLIENT=remmina but Remmina is not installed.")
        elif requested == "freerdp":
            error("WINAPPS_RDP_CLIENT=freerdp but FreeRDP (xfreerdp3/xfreerdp) is not installed.")
        else:
            error("No RDP client found: install Remmina or FreeRDP (xfreerdp3/xfreerdp).")
        return 1

    if selected == "remmina":
        ensure_remmina_quality_pref(pref_file=pref_file, env=environment)
        profile = write_profile(
            which, host, port, username, env=environment, profile_dir_path=profile_dir_path
        )
        _, display_name, remmina_log, _ = PROFILE_INFO[which]
        stored = store_remmina_password(profile, password, display_name)
        if not stored:
            warn("Could not store the Remmina password in the keyring; falling back to FreeRDP.")
            if not (shutil.which("xfreerdp3") or shutil.which("xfreerdp")):
                error("Remmina password storage failed and FreeRDP is not installed.")
                return 1
        else:
            info(f"Connecting to {target_label} at {server} via Remmina ({profile})...")
            rc, _pid = launch_remmina(profile, state_dir() / remmina_log)
            if rc != 0:
                error("Failed to start Remmina.")
                return rc
            return 0

    _, _, _, freerdp_log = PROFILE_INFO[which]
    info(f"Connecting to {target_label} at {server} via FreeRDP...")
    rc, _pid = launch_freerdp(
        which, host, port, username, password, state_dir() / freerdp_log, env=environment
    )
    if rc != 0:
        error("Failed to start FreeRDP (xfreerdp3/xfreerdp).")
    return rc


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="Launch a WinApps VM desktop via Remmina or FreeRDP.")
    parser.add_argument("--which", choices=("main", "temp"), default="main")
    parser.add_argument("--host")
    parser.add_argument("--port", type=int, default=3389)
    parser.add_argument("--username")
    parser.add_argument("--password-stdin", action="store_true")
    parser.add_argument("--client", choices=("auto", "remmina", "freerdp"))
    parser.add_argument(
        "--focus-existing",
        action="store_true",
        help="Focus the existing connected Remmina window if there is one, without reconnecting.",
    )
    args = parser.parse_args(argv)

    env = wb.load_env()
    if args.focus_existing:
        if focus_existing_session(args.which, env=env):
            print("[INFO] Already connected; focusing existing WinApps window.")
            return 0
        return 1
    if not args.host:
        parser.error("--host is required")
    if not args.username:
        parser.error("--username is required")

    password = ""
    if args.password_stdin:
        password = sys.stdin.readline().rstrip("\r\n")

    return launch_rdp(
        args.which,
        host=args.host,
        port=args.port,
        username=args.username,
        password=password,
        env=env,
        client=args.client,
        info=lambda msg: print(f"[INFO] {msg}"),
        warn=lambda msg: print(f"[WARN] {msg}"),
        error=lambda msg: print(f"[ERR ] {msg}"),
    )


if __name__ == "__main__":
    sys.exit(main())
