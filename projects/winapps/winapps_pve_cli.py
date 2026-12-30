#!/usr/bin/env python3
"""Lifecycle commands for the Proxmox backend.

setup.fish delegates lifecycle commands here when WINAPPS_BACKEND=proxmox.
The local Docker backend keeps its original setup.fish implementation, so
behaviour on machines that stay on Docker is unchanged.
"""

import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

import winapps_backend as wb

BASE_DIR = Path(__file__).resolve().parent
ICON_FILE = BASE_DIR / "winapps.png"
LOG_DIR = Path.home() / ".local" / "state" / "winapps"
STATE_FILE = (
    Path(os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}") / "winapps" / "state.json"
)
DAEMON_SCRIPT = BASE_DIR / "winapps_daemon.py"
SYSTEMD_UNIT = Path.home() / ".config" / "systemd" / "user" / "winapps-idle.service"

GREEN = "\033[32m"
RED = "\033[31m"
YELLOW = "\033[33m"
CYAN = "\033[36m"
RESET = "\033[0m"


def _print(color, tag, message):
    print(f"{color}[{tag}]{RESET} {message}")


def log_info(msg):
    _print(CYAN, "INFO", msg)


def log_ok(msg):
    _print(GREEN, " OK ", msg)


def log_warn(msg):
    _print(YELLOW, "WARN", msg)


def log_error(msg):
    _print(RED, "ERR ", msg)


def notify(title, body, urgency="normal", app="WinApps"):
    if not shutil.which("notify-send"):
        return
    cmd = ["notify-send", "-a", app, "-u", urgency]
    if ICON_FILE.exists():
        cmd += ["-i", str(ICON_FILE)]
    cmd += [title, body]
    subprocess.run(cmd, check=False)


def ensure_daemon():
    if SYSTEMD_UNIT.exists():
        subprocess.run(
            ["systemctl", "--user", "daemon-reload"],
            check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        res = subprocess.run(
            ["systemctl", "--user", "enable", "--now", "winapps-idle.service"],
            check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        if res.returncode == 0:
            return
        log_warn("systemd daemon service did not start; falling back to direct execution.")
    running = subprocess.run(
        ["pgrep", "-f", str(DAEMON_SCRIPT)],
        check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    ).returncode == 0
    if not running:
        LOG_DIR.mkdir(parents=True, exist_ok=True)
        with open(LOG_DIR / "daemon.log", "ab") as log:
            subprocess.Popen(
                ["python3", str(DAEMON_SCRIPT)],
                stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True,
            )


def stop_daemon():
    if SYSTEMD_UNIT.exists():
        subprocess.run(
            ["systemctl", "--user", "stop", "winapps-idle.service"],
            check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
    subprocess.run(
        ["pkill", "-TERM", "-f", str(DAEMON_SCRIPT)],
        check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )


def credentials(env, temp=False):
    # On Proxmox both VMs come from the same golden image, so both use the
    # main credentials (temp.env exists only for the local Docker temp VM).
    username = env.get("USERNAME") or env.get("WINAPPS_USERNAME") or os.environ.get("USER", "unreal")
    password = env.get("PASSWORD", "")
    if temp and env.get("WINAPPS_TEMP_CREDENTIALS") == "separate":
        temp_env = wb.load_env(BASE_DIR / "temp.env")
        username = temp_env.get("USERNAME", username)
        password = temp_env.get("PASSWORD", password)
    return username, password


def require_proxmox(backend):
    if not isinstance(backend, wb.ProxmoxBackend):
        log_error("This command handler is for the proxmox backend; set WINAPPS_BACKEND=proxmox in .env")
        return False
    return True


def rdp_launch(backend, env, which="main"):
    if which == "main":
        status = backend.vm_status_raw(backend.perm_vmid)
        if status == "paused":
            log_info("Windows VM is paused; resuming...")
            backend.qm("resume", backend.perm_vmid)
        elif status != "running":
            log_info("Windows VM is off; starting it first...")
            if cmd_up(backend, env) != 0:
                return 1
        ip = backend.main_ip(refresh=True)
        if not ip:
            log_error("Could not determine the Windows VM IP address.")
            return 1
        notify("Windows Starting", "Waiting for RDP service to become ready...")
        if not backend.wait_rdp("main", timeout=180):
            log_error("Timed out waiting for the RDP service to become ready.")
            notify("Connection Failed", "Windows RDP service did not respond in time.", "critical")
            return 1
        label = "Windows VM"
    else:
        status = backend.vm_status_raw(backend.temp_vmid)
        if status == "paused":
            backend.qm("resume", backend.temp_vmid)
        elif status != "running":
            log_info("Disposable VM is off; starting it (fresh clone)...")
            if cmd_temp_up(backend, env, []) != 0:
                return 1
        ip = backend.temp_ip(refresh=True)
        if not ip:
            log_error("Could not determine the disposable VM IP address.")
            return 1
        notify("Windows Temp Starting", "Waiting for RDP service to become ready...", app="WinAppsTemp")
        if not backend.wait_rdp("temp", timeout=180):
            log_error("Timed out waiting for the disposable VM RDP service to become ready.")
            notify("Connection Failed", "Disposable Windows RDP service did not respond in time.",
                   "critical", app="WinAppsTemp")
            return 1
        label = "Disposable Windows VM"

    user, password = credentials(env, temp=(which != "main"))
    rdp_bin = shutil.which("xfreerdp3") or shutil.which("xfreerdp")
    if not rdp_bin:
        log_error("freerdp not found!")
        return 1
    log_info(f"Connecting to {label} at {ip} via FreeRDP...")
    args = [
        rdp_bin, f"/v:{ip}:3389", f"/u:{user}", "/sec:nla", "/cert:ignore",
        "/dynamic-resolution", "/sound", "/microphone", "+clipboard",
    ]
    LOG_DIR.mkdir(parents=True, exist_ok=True)
    log_path = LOG_DIR / ("xfreerdp.log" if which == "main" else "xfreerdp-temp.log")
    rc, help_out, help_err = wb.run([rdp_bin, "/help"], timeout=8)
    supports_stdin = "from-stdin" in (help_out + help_err)
    with open(log_path, "ab") as log:
        if supports_stdin:
            args.append("/from-stdin:force")
            proc = subprocess.Popen(
                args, stdin=subprocess.PIPE, stdout=log, stderr=log, start_new_session=True
            )
            try:
                proc.stdin.write((password + "\n").encode())
                proc.stdin.close()
            except OSError:
                pass
        else:
            log_warn("This FreeRDP build does not support /from-stdin; the password will be placed on the command line.")
            args.append(f"/p:{password}")
            subprocess.Popen(
                args, stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True
            )
    if which == "main":
        ensure_daemon()
    return 0


# -------------------------------------------------------------------- commands
def cmd_check(backend, env):
    print(f"{CYAN}===================================================={RESET}")
    print(f"{CYAN}       WinApps Proxmox backend health check        {RESET}")
    print(f"{CYAN}===================================================={RESET}")
    ok = True
    if not backend.reachable():
        log_error(f"Cannot reach Proxmox host '{backend.ssh_host}' over SSH.")
        return 1
    log_ok(f"SSH to Proxmox host '{backend.ssh_host}' works.")
    if shutil.which("xfreerdp3") or shutil.which("xfreerdp"):
        log_ok("FreeRDP client is available.")
    else:
        log_error("FreeRDP (xfreerdp3/xfreerdp) not found.")
        ok = False
    user, _ = credentials(env)
    if env.get("PASSWORD"):
        log_ok(f"Windows credentials configured for user '{user}'.")
    else:
        log_warn("PASSWORD is missing from .env; RDP login will fail.")
    template = backend.template_vmid
    if backend.vm_is_template(template):
        log_ok(f"Golden template VM {template} is ready.")
    else:
        log_error(f"Golden template VM {template} was not found or is not a template.")
        ok = False
    for label, vmid in (("Permanent VM", backend.perm_vmid), ("Disposable VM", backend.temp_vmid)):
        status = backend.vm_status_raw(vmid) if backend.vm_exists(vmid) else "not created"
        print(f"  {label} ({vmid}): {status}")
    golden = backend._golden()
    if golden.get("present"):
        print(f"  Golden template: pve:{template} (linked-clone)")
    return 0 if ok else 1


def cmd_up(backend, env):
    try:
        ready = backend.up()
    except wb.BackendError as exc:
        log_error(str(exc))
        return 1
    ensure_daemon()
    ip = backend.main_ip()
    user, _ = credentials(env)
    log_ok("Windows VM is active." + (f" IP: {ip}" if ip else ""))
    if not ready:
        log_warn("Windows VM started, but RDP is not ready yet.")
    print(f"  Proxmox web console: {backend.web_url()}")
    print(f"  Windows username: {user} (password in .env)")
    return 0


def cmd_down(backend, env):
    try:
        backend.stop_main()
    except wb.BackendError as exc:
        log_error(str(exc))
        return 1
    stop_daemon()
    log_ok("Windows VM and daemon stopped.")
    return 0


def cmd_pause(backend, env):
    try:
        backend.pause_main()
    except wb.BackendError as exc:
        log_error(str(exc))
        return 1
    log_ok("Windows VM paused (suspended on Proxmox).")
    return 0


def cmd_unpause(backend, env):
    try:
        backend.resume_main()
    except wb.BackendError as exc:
        log_error(str(exc))
        return 1
    log_ok("Windows VM is active.")
    return 0


def cmd_status(backend, env):
    data = backend.status()
    print(f"Backend: {data['backend']} (template VM {data['template_vmid']})")
    print(f"Main VM ({backend.perm_vmid}): {data['main']}")
    print(f"Temp VM ({backend.temp_vmid}): {data['temp']}")
    if data.get("main_ip"):
        print(f"Main IP: {data['main_ip']}")
    if data.get("temp_ip"):
        print(f"Temp IP: {data['temp_ip']}")
    golden = data.get("golden", {})
    if golden.get("present"):
        print(f"Golden template: {golden.get('iso')} ({golden.get('copy_mode')})")
    if STATE_FILE.exists():
        print("")
        print(f"{CYAN}Idle-daemon state:{RESET}")
        print(STATE_FILE.read_text())
    return 0


def cmd_web(backend, env, which="main"):
    url = backend.web_url(which)
    log_info(f"Opening Proxmox web console: {url}")
    subprocess.Popen(["xdg-open", url], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return 0


def cmd_temp_up(backend, env, argv):
    if "--from-iso" in argv:
        log_info("Proxmox disposable VM is always a fresh linked clone of the golden template; --from-iso ignored.")
    try:
        ready = backend.temp_up()
    except wb.BackendError as exc:
        log_error(str(exc))
        return 1
    ip = backend.temp_ip()
    log_ok("Disposable VM is running (fresh linked clone)." + (f" IP: {ip}" if ip else ""))
    if not ready:
        log_warn("Disposable VM started, but RDP is not ready yet.")
    print(f"  Proxmox web console: {backend.web_url()}")
    return 0


def cmd_temp_down(backend, env):
    try:
        backend.temp_down()
    except wb.BackendError as exc:
        log_error(str(exc))
        return 1
    log_ok("Disposable VM stopped and its clone disk destroyed.")
    return 0


def cmd_temp_snapshot(backend, env, argv):
    try:
        new_id = backend.temp_snapshot()
    except wb.BackendError as exc:
        log_error(str(exc))
        return 1
    log_ok(f"Golden template updated (VM {new_id}).")
    return 0


def cmd_temp_status(backend, env):
    status = backend.temp_status()
    print(f"Disposable VM ({backend.temp_vmid}): {status}")
    ip = backend.temp_ip()
    if ip:
        print(f"IP: {ip}")
    golden = backend.status().get("golden", {})
    print(f"Golden: {golden}")
    return 0


def cmd_shutdown_or_reboot(backend, env, action):
    try:
        backend.stop_main()
        backend.stop_temp()
    except wb.BackendError as exc:
        log_warn(str(exc))
    stop_daemon()
    cmd = ["omarchy", "system", "shutdown" if action == "shutdown" else "reboot"]
    subprocess.run(cmd, check=False)
    return 0


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    if not argv:
        print("usage: winapps_pve_cli.py <command>")
        return 2
    env = wb.load_env()
    backend = wb.get_backend(env)
    if not require_proxmox(backend):
        return 1
    cmd = argv[0]
    rest = argv[1:]

    if cmd == "check":
        return cmd_check(backend, env)
    if cmd in ("up", "start"):
        return cmd_up(backend, env)
    if cmd in ("down", "stop"):
        return cmd_down(backend, env)
    if cmd == "stop-main":
        try:
            backend.stop_main()
        except wb.BackendError as exc:
            log_error(str(exc))
            return 1
        return 0
    if cmd == "pause":
        return cmd_pause(backend, env)
    if cmd in ("unpause", "resume"):
        return cmd_unpause(backend, env)
    if cmd == "status":
        if "--json" in rest:
            print(json.dumps(backend.status()))
        else:
            return cmd_status(backend, env)
        return 0
    if cmd == "logs":
        which = "temp" if "--temp" in rest else "main"
        vmid = backend.temp_vmid if which == "temp" else backend.perm_vmid
        print(f"VM {vmid} status: {backend.vm_status_raw(vmid)}")
        print("--- qm config ---")
        print(backend.qm("config", vmid, allow_fail=True))
        return 0
    if cmd == "web":
        return cmd_web(backend, env, "main")
    if cmd == "rdp":
        return rdp_launch(backend, env, "main")
    if cmd == "temp-rdp":
        return rdp_launch(backend, env, "temp")
    if cmd in ("temp-up", "temp-start", "temp-reset", "temp-recreate"):
        return cmd_temp_up(backend, env, rest)
    if cmd in ("temp-down", "temp-stop"):
        return cmd_temp_down(backend, env)
    if cmd == "temp-snapshot":
        return cmd_temp_snapshot(backend, env, rest)
    if cmd == "temp-status":
        return cmd_temp_status(backend, env)
    if cmd == "temp-logs":
        print(f"VM {backend.temp_vmid} status: {backend.vm_status_raw(backend.temp_vmid)}")
        print("--- qm config ---")
        print(backend.qm("config", backend.temp_vmid, allow_fail=True))
        return 0
    if cmd == "temp-web":
        return cmd_web(backend, env, "temp")
    if cmd in ("shutdown", "reboot"):
        return cmd_shutdown_or_reboot(backend, env, cmd)
    if cmd == "stop-daemon":
        stop_daemon()
        return 0
    if cmd == "daemon":
        ensure_daemon()
        return 0
    log_error(f"unknown command: {cmd}")
    return 2


if __name__ == "__main__":
    sys.exit(main())
