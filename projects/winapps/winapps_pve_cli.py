#!/usr/bin/env python3
"""Lifecycle commands for the Proxmox backend.

setup.fish delegates lifecycle commands here when WINAPPS_BACKEND=proxmox.
The local Docker backend keeps its original setup.fish implementation, so
behaviour on machines that stay on Docker is unchanged.
"""

import json
import os
import shlex
import shutil
import subprocess
import sys
import time
from pathlib import Path

import winapps_backend as wb
import winapps_osd as osd
import winapps_rdp as rdp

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


def _daemon_service_ready() -> bool:
    try:
        res = subprocess.run(
            [
                "systemctl", "--user", "show", "winapps-idle.service",
                "-p", "ActiveState", "-p", "UnitFileState", "-p", "NeedDaemonReload",
            ],
            check=False, capture_output=True, text=True,
        )
    except OSError:
        return False
    if res.returncode != 0:
        return False
    props = {}
    for line in res.stdout.splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            props[key.strip()] = value.strip()
    return (
        props.get("ActiveState") == "active"
        and props.get("UnitFileState") in ("enabled", "enabled-runtime", "static")
        and props.get("NeedDaemonReload") == "no"
    )


def ensure_daemon():
    if SYSTEMD_UNIT.exists():
        if _daemon_service_ready():
            return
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


def _launch_vm_rdp(env, which, host, port, label):
    user, password = credentials(env, temp=(which != "main"))
    rc = rdp.launch_rdp(
        which,
        host=host,
        port=port,
        username=user,
        password=password,
        env=env,
        label=label,
        info=log_info,
        warn=log_warn,
        error=log_error,
    )
    if rc != 0:
        return rc
    if which == "main":
        ensure_daemon()
    return 0


def _rdp_target(backend, which, env):
    """Return the configured fixed target, falling back to the saved profile."""
    ip = backend.configured_ip(which)
    if ip:
        return ip, 3389
    saved = rdp.read_profile_server(which, env=env)
    if saved:
        return saved
    return None


def _vm_action(backend, vmid, action):
    try:
        backend.qm(action, vmid)
        return True
    except wb.BackendError as exc:
        log_error(str(exc))
        return False


def rdp_launch(backend, env, which="main"):
    if rdp.focus_existing_session(which, env=env):
        log_info("Already connected; focusing existing WinApps window.")
        return 0

    # Fast path: probe the explicitly configured target (or saved profile if
    # the machine has no fixed IP). No Proxmox discovery is needed.
    target = _rdp_target(backend, which, env)
    if target:
        host, port = target
        if host not in ("127.0.0.1", "localhost", "::1") and wb.rdp_probe(host, port):
            label = "Windows VM" if which == "main" else "Disposable Windows VM"
            return _launch_vm_rdp(env, which, host, port, label)

    if which == "main":
        vmid = backend.perm_vmid
        status = backend.vm_status_raw(vmid)
        if status == "paused":
            log_info("Windows VM is paused; resuming...")
            osd.show("Windows VM is suspended — resuming...", icon="media-play", duration=180000)
            if not _vm_action(backend, vmid, "resume"):
                osd.close()
                return 1
        elif status == "stopped":
            log_info("Windows VM is off; starting it first...")
            osd.show("Windows VM is off — starting...", icon="media-play", duration=180000)
            if not _vm_action(backend, vmid, "start"):
                osd.close()
                return 1
        elif status != "running":
            log_error(
                f"Main Windows VM ({vmid}) is not available (status: {status}). "
                "Run './setup.fish check' or './setup.fish init'."
            )
            return 1
        else:
            osd.show("Waiting for Windows VM RDP...", icon="display", duration=180000)

        try:
            ip = backend.configured_ip(which) or backend.main_ip(refresh=True)
            if not ip:
                log_error("Could not determine the Windows VM IP address.")
                return 1
            if not backend.wait_rdp("main", timeout=180):
                log_error("Timed out waiting for the RDP service to become ready.")
                notify("Connection Failed", "Windows RDP service did not respond in time.", "critical")
                return 1
            return _launch_vm_rdp(env, which, ip, 3389, "Windows VM")
        finally:
            osd.close()

    vmid = backend.temp_vmid
    status = backend.vm_status_raw(vmid)
    if status == "paused":
        log_info("Disposable VM is paused; resuming...")
        osd.show("Disposable VM is suspended — resuming...", icon="media-play", duration=180000)
        if not _vm_action(backend, vmid, "resume"):
            osd.close()
            return 1
    elif status != "running":
        log_info("Disposable VM is off; starting it (fresh clone)...")
        osd.show("Disposable VM is off — starting...", icon="media-play", duration=180000)
        try:
            if cmd_temp_up(backend, env, []) != 0:
                return 1
            ip = backend.configured_ip(which) or backend.temp_ip(refresh=True)
            if not ip:
                log_error("Could not determine the disposable VM IP address.")
                return 1
            return _launch_vm_rdp(env, which, ip, 3389, "Disposable Windows VM")
        finally:
            osd.close()
    else:
        osd.show("Waiting for disposable VM RDP...", icon="display", duration=180000)

    try:
        ip = backend.configured_ip(which) or backend.temp_ip(refresh=True)
        if not ip:
            log_error("Could not determine the disposable Windows VM IP address.")
            return 1
        if not backend.wait_rdp("temp", timeout=180):
            log_error("Timed out waiting for the disposable Windows VM RDP service to become ready.")
            notify("Connection Failed", "Disposable Windows RDP service did not respond in time.",
                   "critical", app="WinAppsTemp")
            return 1
        return _launch_vm_rdp(env, which, ip, 3389, "Disposable Windows VM")
    finally:
        osd.close()


# --------------------------------------------------------------- provisioning
DEFAULT_ANSWER_ISO_NAME = "winapps-answer.iso"
DEFAULT_PROVISION_TIMEOUT = 3600


class ProvisionError(Exception):
    pass


def _iso_dir(env):
    return (env.get("PVE_ISO_DIR") or "/var/lib/vz/template/iso").rstrip("/")


def _iso_storage(env):
    return (env.get("PVE_ISO_STORAGE") or "local").strip()


def _remote_iso_path(env, name):
    return f"{_iso_dir(env)}/{name}"


def _remote_file_exists(backend, path):
    out = backend.ssh(f"test -f {shlex.quote(path)} && echo yes", timeout=20)
    return out.strip() == "yes"


def _upload_to_proxmox(backend, local_path, remote_path, timeout=3600):
    local_path = Path(local_path)
    if not local_path.is_file():
        raise ProvisionError(f"فایل پیدا نشد: {local_path}")
    size_gib = local_path.stat().st_size / (1024 ** 3)
    log_info(f"Uploading {local_path.name} ({size_gib:.1f} GiB) to Proxmox...")
    cmd = [
        "scp", "-o", "BatchMode=yes",
        "-P", str(backend.ssh_port),
        str(local_path),
        f"{backend.ssh_host}:{remote_path}",
    ]
    rc, _out, err = wb.run(cmd, timeout=timeout)
    if rc != 0:
        raise ProvisionError(f"scp failed: {err.strip() or 'unknown error'}")


def _build_answer_iso():
    local = BASE_DIR / "proxmox" / "dist" / "winapps-answer.iso"
    if local.is_file():
        return local
    candidates = [
        BASE_DIR / "proxmox" / "build-answer-iso.sh",
        BASE_DIR / "proxmox" / "executable_build-answer-iso.sh",
    ]
    script = next((p for p in candidates if p.is_file()), None)
    if script is None:
        raise ProvisionError("سازندهٔ ISO پاسخ پیدا نشد؛ ./setup.fish build-answer-iso را بررسی کن.")
    log_info("Answer ISO not found; building it...")
    rc, out, err = wb.run(["bash", str(script)], timeout=600, cwd=str(BASE_DIR))
    if rc != 0 or not local.is_file():
        detail = (err or out).strip().splitlines()[-1:] or ["unknown error"]
        raise ProvisionError(f"ساخت ISO پاسخ ناموفق بود: {detail[0]}")
    return local


def _ensure_golden_isos(backend, env, dry_run=False):
    windows_local = (env.get("WINAPPS_ISO_PATH") or "").strip()
    if not windows_local:
        raise ProvisionError("WINAPPS_ISO_PATH در .env تنظیم نشده است؛ ./setup.fish init را اجرا کن.")
    windows_name = Path(windows_local).name
    answer_name = (env.get("PVE_ANSWER_ISO") or DEFAULT_ANSWER_ISO_NAME).strip()
    if not answer_name:
        answer_name = DEFAULT_ANSWER_ISO_NAME

    for label, local_path, name, is_answer in (
        ("Windows", Path(windows_local), windows_name, False),
        ("Answer", BASE_DIR / "proxmox" / "dist" / "winapps-answer.iso", answer_name, True),
    ):
        remote_path = _remote_iso_path(env, name)
        if _remote_file_exists(backend, remote_path):
            log_info(f"{label} ISO already exists on Proxmox: {remote_path}")
            continue
        if dry_run:
            log_info(f"[dry-run] Would upload {label} ISO to {remote_path}")
            continue
        if is_answer:
            local_path = _build_answer_iso()
        elif not local_path.is_file():
            raise ProvisionError(f"فایل ISO ویندوز پیدا نشد: {local_path}")
        _upload_to_proxmox(backend, local_path, remote_path)
        log_ok(f"{label} ISO uploaded to {remote_path}")
    return windows_name, answer_name


def _create_golden_vm(backend, env, vmid, windows_iso, answer_iso):
    storage = _iso_storage(env)
    backend.qm(
        "create", vmid,
        "--name", "winapps-golden",
        "--ostype", "win11",
        "--machine", "q35",
        "--bios", "ovmf",
        "--cpu", "host",
        "--cores", "3",
        "--sockets", "1",
        "--memory", "5120",
        "--balloon", "2048",
        "--vga", "std",
        "--agent", "enabled=1",
        "--onboot", "0",
        "--net0", "e1000,bridge=vmbr0",
        "--net1", "e1000,bridge=vmbr0,tag=400",
        "--efidisk0", "local-lvm:0,efitype=4m,ms-cert=2023k,pre-enrolled-keys=1,size=4M",
        "--tpmstate0", "local-lvm:0,version=v2.0",
        "--sata0", "local-lvm:64,discard=on,ssd=1",
        "--ide2", f"{storage}:iso/{windows_iso},media=cdrom",
        "--sata1", f"{storage}:iso/{answer_iso},media=cdrom",
        "--boot", "order=ide2;sata0",
        timeout=180,
    )
    backend.qm("start", vmid, timeout=60)
    log_ok(f"Golden VM {vmid} created and started.")


def _firstlogon_done(backend, vmid):
    command = (
        f'qm guest exec {int(vmid)} --synchronous 1 -- '
        f'cmd.exe /c "findstr /C:DONE C:\\winapps-firstlogon.log"'
    )
    out = backend.ssh(command, timeout=25).strip()
    if not out:
        return False
    start = out.find("{")
    if start == -1:
        return False
    try:
        data = json.loads(out[start:])
    except ValueError:
        return False
    return data.get("exitcode") == 0 and "DONE" in str(data.get("out-data", ""))


def _wait_for_firstlogon(backend, vmid, timeout):
    deadline = time.monotonic() + max(1, timeout)
    next_report = 0.0
    while True:
        if _firstlogon_done(backend, vmid):
            return True
        now = time.monotonic()
        if now >= deadline:
            return False
        if now >= next_report:
            status = backend.vm_status_raw(vmid)
            if status not in ("running", "paused"):
                log_warn(f"Golden VM {vmid} is not running (status: {status}).")
                return False
            remaining = int(deadline - now)
            log_info(f"Waiting for Windows installation/firstlogon on VM {vmid}... {remaining}s left")
            next_report = now + 60
        time.sleep(10)


def _finalize_golden(backend, vmid):
    log_info(f"Stopping golden VM {vmid} cleanly before templating...")
    backend._stop_vm(vmid, timeout=180)
    if not backend._wait_stopped(vmid, 30):
        raise ProvisionError(f"Golden VM {vmid} did not stop; cannot convert to template.")
    backend.qm(
        "set", vmid,
        "--delete", "ide2", "--delete", "sata1",
        "--boot", "order=sata0",
        timeout=60,
    )
    backend.qm("template", vmid, timeout=60)
    backend._set_template_vmid(vmid)
    log_ok(f"Golden template VM {vmid} is ready.")


def _provision_golden(backend, env, *, no_wait=False, timeout=DEFAULT_PROVISION_TIMEOUT,
                      dry_run=False):
    vmid = backend.template_vmid
    if backend.vm_is_template(vmid):
        log_info(f"Golden template VM {vmid} already exists; skipping.")
        return vmid, True
    exists = backend.vm_exists(vmid)
    if dry_run:
        if exists:
            log_info(f"[dry-run] Would resume existing golden VM {vmid} and convert it to a template.")
        else:
            log_info(
                f"[dry-run] Would upload missing ISOs, create golden VM {vmid}, "
                "wait for firstlogon DONE, stop it, remove ISOs and make a template."
            )
        return vmid, False

    if exists:
        status = backend.vm_status_raw(vmid)
        if status == "stopped":
            log_info(f"Golden VM {vmid} exists but is stopped; starting it...")
            backend.qm("start", vmid, timeout=60)
        elif status == "paused":
            log_info(f"Golden VM {vmid} is paused; resuming it...")
            backend.qm("resume", vmid, timeout=60)
        log_info(f"Resuming golden VM {vmid}...")
    else:
        windows_iso, answer_iso = _ensure_golden_isos(backend, env)
        _create_golden_vm(backend, env, vmid, windows_iso, answer_iso)

    if no_wait:
        log_info(
            "Windows is installing. When C:\\winapps-firstlogon.log reaches DONE, "
            "run './setup.fish create-vms' again to finish the template."
        )
        return vmid, False
    if not _wait_for_firstlogon(backend, vmid, timeout):
        raise ProvisionError(
            "Timed out waiting for Windows installation/firstlogon. "
            "The VM is left running; rerun './setup.fish create-vms' later."
        )
    _finalize_golden(backend, vmid)
    return vmid, True


def _ensure_permanent_vm(backend, env, template_vmid, *, dry_run=False):
    perm = backend.perm_vmid
    if backend.vm_exists(perm):
        log_info(f"Permanent VM {perm} already exists; skipping.")
        return
    if dry_run:
        log_info(f"[dry-run] Would clone template {template_vmid} to permanent VM {perm} (full clone).")
        return
    backend.qm(
        "clone", template_vmid, perm,
        "--name", "winapps", "--full", "1",
        timeout=600,
    )
    log_ok(f"Permanent VM {perm} created from template {template_vmid}.")
    mac = backend._net0_mac(perm)
    ip = (env.get("PVE_MAIN_IP") or "").strip()
    if mac:
        hint = f" — reserve {ip} for it in the router" if ip else ""
        log_info(f"Permanent VM {perm} net0 MAC: {mac}{hint}.")


def cmd_create_vms(backend, env, argv):
    golden_only = "--golden-only" in argv
    skip_golden = "--skip-golden" in argv
    no_wait = "--no-wait" in argv
    dry_run = "--dry-run" in argv
    timeout = DEFAULT_PROVISION_TIMEOUT
    if "--timeout" in argv:
        idx = argv.index("--timeout")
        try:
            timeout = int(argv[idx + 1])
        except (IndexError, ValueError):
            log_error("--timeout requires a number of seconds.")
            return 2
        if timeout <= 0:
            log_error("--timeout must be greater than zero.")
            return 2
    if "-h" in argv or "--help" in argv:
        print(
            "usage: ./setup.fish create-vms [--golden-only] [--skip-golden] "
            "[--no-wait] [--timeout SECONDS] [--dry-run]"
        )
        return 0
    if not backend.reachable():
        log_error(f"Cannot reach Proxmox host '{backend.ssh_host}' over SSH.")
        return 1

    template_vmid = backend.template_vmid
    if skip_golden:
        if not backend.vm_is_template(template_vmid):
            log_error(f"Golden template VM {template_vmid} was not found or is not a template.")
            return 1
        ready = True
    else:
        try:
            template_vmid, ready = _provision_golden(
                backend, env, no_wait=no_wait, timeout=timeout, dry_run=dry_run
            )
        except ProvisionError as exc:
            log_error(str(exc))
            return 1
    if golden_only:
        return 0
    if not ready and not dry_run:
        log_info("Permanent VM clone is deferred until the golden template is ready.")
        return 0
    try:
        _ensure_permanent_vm(backend, env, template_vmid, dry_run=dry_run)
    except (ProvisionError, wb.BackendError) as exc:
        log_error(str(exc))
        return 1
    if not dry_run:
        log_info("VM provisioning complete. Use './setup.fish up' or './setup.fish temp-up'.")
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
    requested_client = (env.get("WINAPPS_RDP_CLIENT") or "auto").strip().lower()
    has_remmina = bool(shutil.which("remmina"))
    has_freerdp = bool(shutil.which("xfreerdp3") or shutil.which("xfreerdp"))
    if requested_client == "remmina":
        client_ok = has_remmina
    elif requested_client == "freerdp":
        client_ok = has_freerdp
    else:
        client_ok = has_remmina or has_freerdp
    if client_ok:
        if has_remmina and requested_client != "freerdp":
            log_ok("RDP client: Remmina is available (generated per-VM profiles).")
        else:
            log_ok("RDP client: FreeRDP is available (fallback).")
    else:
        log_error("No usable RDP client found (run './setup.fish deps' to install Remmina).")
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
    if cmd in ("create-vms", "provision"):
        return cmd_create_vms(backend, env, rest)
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
