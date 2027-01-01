#!/usr/bin/env python3
"""Backend abstraction for WinApps.

Two backends are supported:

* ``local``   - the original Docker (dockur/windows) stack on this machine.
* ``proxmox`` - native Proxmox VE virtual machines managed over SSH.

The backend is selected with ``WINAPPS_BACKEND`` in the local ``.env`` file
(or the environment). When unset, ``local`` is used so existing machines keep
working with no configuration change.
"""

import ipaddress
import json
import os
import re
import shlex
import socket
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent
ENV_FILE = BASE_DIR / ".env"
STATE_DIR = Path.home() / ".local" / "state" / "winapps"
PVE_STATE_FILE = STATE_DIR / "pve-state.json"
LOCAL_STATE_FILE = STATE_DIR / "local-state.json"

DEFAULT_CONTAINER = "WinApps"
DEFAULT_TEMP_CONTAINER = "WinAppsTemp"
DEFAULT_LAN_SUBNET = "192.168.0.0/24"
DEFAULT_MAIN_CONTAINER_IP = "192.168.0.253"
DEFAULT_TEMP_CONTAINER_IP = "192.168.0.254"
DEFAULT_MAIN_MAC = "02:AA:BB:CC:DD:01"
DEFAULT_TEMP_MAC = "02:AA:BB:CC:DD:02"

# How long a discovered VM IP stays valid for its MAC address.
IP_CACHE_TTL = 600
# Throttle active LAN pings (which populate the kernel neighbor table) so
# wait loops across separate CLI processes do not spam the network.
SWEEP_MIN_INTERVAL = 8


def load_env(path: Path = ENV_FILE) -> dict:
    data = {}
    if path.exists():
        try:
            for raw in path.read_text().splitlines():
                line = raw.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                key, value = line.split("=", 1)
                value = value.strip()
                if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
                    value = value[1:-1]
                data[key.strip()] = value
        except OSError:
            pass
    # Process environment always wins over the file.
    for key, value in os.environ.items():
        data[key] = value
    return data


def run(cmd, *, timeout=60, check=False, input_text=None, cwd=None):
    try:
        res = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
            input=input_text,
            cwd=cwd,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        if check:
            raise RuntimeError(str(exc))
        return 255, "", str(exc)
    if check and res.returncode != 0:
        raise RuntimeError(
            f"command failed ({res.returncode}): {' '.join(cmd)}\n{res.stderr.strip()}"
        )
    return res.returncode, res.stdout, res.stderr


class BackendError(Exception):
    pass


class LocalBackend:
    name = "local"
    main_container = DEFAULT_CONTAINER
    temp_container = DEFAULT_TEMP_CONTAINER

    def __init__(self, env=None):
        self.env = load_env() if env is None else env
        self.main_container = self.env.get("WINAPPS_MAIN_CONTAINER", DEFAULT_CONTAINER)
        self.temp_container = self.env.get("WINAPPS_TEMP_CONTAINER", DEFAULT_TEMP_CONTAINER)
        self.lan_subnet = self.env.get("WINAPPS_LAN_SUBNET", DEFAULT_LAN_SUBNET)
        self._guest_ip_cache = {}
        self._last_sweep = 0.0

    # ------------------------------------------------------------- helpers
    @staticmethod
    def _which(which: str) -> str:
        return "temp" if which == "temp" else "main"

    def _container_ip(self, which: str = "main") -> str:
        key = "WINAPPS_MAIN_CONTAINER_IP" if self._which(which) == "main" else "WINAPPS_TEMP_CONTAINER_IP"
        default = DEFAULT_MAIN_CONTAINER_IP if self._which(which) == "main" else DEFAULT_TEMP_CONTAINER_IP
        return (self.env.get(key) or default).strip()

    def _guest_mac(self, which: str = "main") -> str:
        key = "WINAPPS_MAIN_MAC" if self._which(which) == "main" else "WINAPPS_TEMP_MAC"
        default = DEFAULT_MAIN_MAC if self._which(which) == "main" else DEFAULT_TEMP_MAC
        return (self.env.get(key) or default).strip().lower()

    def _configured_guest_ip(self, which: str = "main") -> str:
        key = "WINAPPS_MAIN_GUEST_IP" if self._which(which) == "main" else "WINAPPS_TEMP_GUEST_IP"
        return (self.env.get(key) or "").strip()

    def _docker_status(self, container: str) -> str:
        rc, out, _ = run(
            ["docker", "inspect", "-f", "{{.State.Status}}", container],
            timeout=10,
        )
        if rc != 0:
            return "none"
        status = out.strip().lower()
        return status or "none"

    def docker_available(self) -> bool:
        rc, _, _ = run(["docker", "version"], timeout=10)
        return rc == 0

    def _golden(self) -> dict:
        meta = Path(
            self.env.get(
                "WINAPPS_TEMP_GOLDEN_DIR",
                str(Path.home() / ".local" / "state" / "winapps" / "temp-golden"),
            )
        ) / "meta.json"
        try:
            data = json.loads(meta.read_text())
            captured = int(data.get("captured_at", 0))
            if captured > 0:
                return {
                    "present": True,
                    "captured_at": captured,
                    "iso": str(data.get("iso", "")),
                    "copy_mode": str(data.get("copy_mode", "")),
                }
        except Exception:
            pass
        return {"present": False, "captured_at": 0, "iso": "", "copy_mode": ""}

    # ---------------------------------------------------- local LAN discovery
    def _load_state(self) -> dict:
        try:
            if LOCAL_STATE_FILE.exists():
                data = json.loads(LOCAL_STATE_FILE.read_text())
                if isinstance(data, dict):
                    return data
        except Exception:
            pass
        return {}

    def _save_state(self, data: dict):
        try:
            STATE_DIR.mkdir(parents=True, exist_ok=True)
            tmp = LOCAL_STATE_FILE.with_name(f".local-state.{os.getpid()}.tmp")
            tmp.write_text(json.dumps(data, indent=2))
            os.replace(tmp, LOCAL_STATE_FILE)
        except OSError:
            pass

    def _cached_ip(self, which: str, mac: str) -> str:
        if not mac:
            return ""
        now = time.time()
        key = self._which(which)
        entry = self._guest_ip_cache.get(key)
        if entry and entry.get("mac") == mac and entry.get("ip"):
            if now - float(entry.get("ts", 0)) < IP_CACHE_TTL:
                return str(entry["ip"])
        state = self._load_state()
        entry = (state.get("ips") or {}).get(key) or {}
        if entry.get("mac") == mac and entry.get("ip"):
            if now - float(entry.get("ts", 0)) < IP_CACHE_TTL:
                self._guest_ip_cache[key] = dict(entry)
                return str(entry["ip"])
        return ""

    def _store_ip(self, which: str, mac: str, ip: str):
        if not mac or not ip:
            return
        key = self._which(which)
        entry = {"mac": mac, "ip": ip, "ts": int(time.time())}
        self._guest_ip_cache[key] = entry
        state = self._load_state()
        ips = state.get("ips")
        if not isinstance(ips, dict):
            ips = {}
        ips[key] = entry
        state["ips"] = ips
        self._save_state(state)

    def _clear_ip(self, which: str):
        key = self._which(which)
        self._guest_ip_cache.pop(key, None)
        state = self._load_state()
        ips = state.get("ips")
        if isinstance(ips, dict) and key in ips:
            del ips[key]
            state["ips"] = ips
            self._save_state(state)

    def _neigh_candidates(self, mac: str):
        """Return ``[(ip, state)]`` entries from the host neighbor table for MAC."""
        if not mac:
            return []
        rc, out, _ = run(["ip", "-4", "neigh", "show"], timeout=10)
        if rc != 0:
            return []
        mac_l = mac.lower()
        found = []
        for line in out.splitlines():
            parts = line.split()
            if len(parts) < 4 or "lladdr" not in parts:
                continue
            try:
                ip = str(ipaddress.IPv4Address(parts[0]))
            except ValueError:
                continue
            idx = parts.index("lladdr")
            if idx + 1 >= len(parts) or parts[idx + 1].lower() != mac_l:
                continue
            state = parts[-1].upper()
            if state in ("FAILED", "INCOMPLETE"):
                continue
            if all(ip != existing for existing, _ in found):
                found.append((ip, state))
        return found

    @staticmethod
    def _best_neighbor(candidates):
        priority = {
            "REACHABLE": 0,
            "PERMANENT": 0,
            "DELAY": 1,
            "PROBE": 1,
            "STALE": 2,
        }
        ordered = sorted(
            candidates,
            key=lambda item: priority.get(item[1].upper(), 3),
        )
        return ordered[0] if ordered else None

    def _ping_sweep(self):
        try:
            net = ipaddress.ip_network(self.lan_subnet, strict=False)
        except ValueError:
            return
        if net.version != 4:
            return
        hosts = list(net.hosts())
        if not hosts or len(hosts) > 1024:
            return

        def ping_one(host):
            run(["ping", "-c1", "-W1", "-n", str(host)], timeout=2)

        with ThreadPoolExecutor(max_workers=min(64, len(hosts))) as pool:
            list(pool.map(ping_one, hosts))

    def _resolve_guest_ip(self, which: str = "main", refresh: bool = False) -> str:
        override = self._configured_guest_ip(which)
        if override:
            return override
        mac = self._guest_mac(which)
        if not mac:
            return ""
        if not refresh:
            cached = self._cached_ip(which, mac)
            if cached:
                return cached
            candidates = self._neigh_candidates(mac)
            best = self._best_neighbor(candidates)
            if best:
                self._store_ip(which, mac, best[0])
                return best[0]
            return ""

        # refresh=True: trust a reachable neighbor entry, otherwise run a
        # throttled ARP sweep to pick up a fresh DHCP lease.
        candidates = self._neigh_candidates(mac)
        best = self._best_neighbor(candidates)
        if best and best[1].upper() not in ("STALE", "DELAY", "PROBE"):
            self._store_ip(which, mac, best[0])
            return best[0]
        now = time.time()
        state = self._load_state()
        last_sweep = max(self._last_sweep, float(state.get("last_sweep", 0) or 0))
        if now - last_sweep >= SWEEP_MIN_INTERVAL:
            self._last_sweep = now
            state["last_sweep"] = now
            self._save_state(state)
            self._ping_sweep()
            candidates = self._neigh_candidates(mac)
            best = self._best_neighbor(candidates)
        if best:
            self._store_ip(which, mac, best[0])
            return best[0]
        return ""

    def _known_guest_ip(self, which: str = "main") -> str:
        override = self._configured_guest_ip(which)
        if override:
            return override
        mac = self._guest_mac(which)
        if not mac:
            return ""
        cached = self._cached_ip(which, mac)
        if cached:
            return cached
        best = self._best_neighbor(self._neigh_candidates(mac))
        if best:
            self._store_ip(which, mac, best[0])
            return best[0]
        return ""

    # -------------------------------------------------------------- status
    def status(self) -> dict:
        main = self._docker_status(self.main_container)
        temp = self._docker_status(self.temp_container)
        return {
            "backend": self.name,
            "main": main,
            "temp": temp,
            "available": self.docker_available(),
            "golden": self._golden(),
            "main_ip": self._known_guest_ip("main") if main in ("running", "paused") else "",
            "temp_ip": self._known_guest_ip("temp") if temp in ("running", "paused") else "",
        }

    def main_status(self) -> str:
        return self._docker_status(self.main_container)

    def temp_status(self) -> str:
        return self._docker_status(self.temp_container)

    def main_ip(self, refresh: bool = False) -> str:
        return self._resolve_guest_ip("main", refresh)

    def temp_ip(self, refresh: bool = False) -> str:
        return self._resolve_guest_ip("temp", refresh)

    def session_ips(self):
        ips = set()
        for which, container in (("main", self.main_container), ("temp", self.temp_container)):
            if self._docker_status(container) != "running":
                continue
            container_ip = self._container_ip(which)
            if container_ip:
                ips.add(container_ip)
            guest_ip = self._known_guest_ip(which)
            if guest_ip:
                ips.add(guest_ip)
        return ips

    # ------------------------------------------------------------- actions
    def pause_main(self):
        run(["docker", "pause", self.main_container], check=False)

    def resume_main(self):
        run(["docker", "unpause", self.main_container], check=False)

    def _compose_stop(self, compose_file: str, project: str, container: str, timeout: int = 120):
        status = self._docker_status(container)
        if status == "paused":
            run(["docker", "unpause", container], check=False)
        if status in ("running", "paused", "restarting"):
            run(
                [
                    "docker", "compose", "-p", project, "-f", compose_file,
                    "stop", "-t", str(timeout),
                ],
                timeout=timeout + 30,
                cwd=str(BASE_DIR),
            )

    def stop_main(self):
        self._compose_stop(
            str(BASE_DIR / "compose.yml"), "winapps", self.main_container
        )
        self._clear_ip("main")

    def stop_temp(self, timeout: int = 120, destroy: bool = True):
        self._compose_stop(
            str(BASE_DIR / "compose.temp.yml"), "winapps-temp", self.temp_container, timeout
        )
        self._clear_ip("temp")

    def web_url(self, which: str = "main") -> str:
        return f"http://{self._container_ip(which)}:8006"

    def wait_rdp(self, which: str = "main", timeout: int = 120) -> bool:
        override = self._configured_guest_ip(which)
        if override:
            return _wait_rdp(override, 3389, timeout)
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            ip = self._resolve_guest_ip(which, refresh=True)
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            if ip and _wait_rdp(ip, 3389, min(5, max(1, int(remaining)))):
                return True
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            time.sleep(min(2, remaining))
        return False


class ProxmoxBackend:
    name = "proxmox"

    def __init__(self, env=None):
        self.env = load_env() if env is None else env
        self.ssh_host = self.env.get("PVE_SSH_HOST", "proxmox")
        self.ssh_port = self.env.get("PVE_SSH_PORT", "22")
        self.perm_vmid = int(self.env.get("PVE_PERM_VMID", "110"))
        self.temp_vmid = int(self.env.get("PVE_TEMP_VMID", "111"))
        self._ip_cache = {}
        self._last_sweep = 0.0

    # --------------------------------------------------------------- state
    def _load_state(self) -> dict:
        try:
            if PVE_STATE_FILE.exists():
                data = json.loads(PVE_STATE_FILE.read_text())
                if isinstance(data, dict):
                    return data
        except Exception:
            pass
        return {}

    def _save_state(self, data: dict):
        try:
            STATE_DIR.mkdir(parents=True, exist_ok=True)
            tmp = PVE_STATE_FILE.with_name(f".pve-state.{os.getpid()}.tmp")
            tmp.write_text(json.dumps(data, indent=2))
            os.replace(tmp, PVE_STATE_FILE)
        except OSError:
            pass

    @property
    def template_vmid(self) -> int:
        # pve-state.json records the template rotated by temp-snapshot, so it
        # takes precedence over the static .env default.
        state = self._load_state()
        configured = self.env.get("PVE_TEMPLATE_VMID")
        if not configured:
            configured = (self.env.get("PVE_TEMPLATE_IDS") or "").split(",")[0].strip()
        try:
            return int(state.get("template_vmid") or configured or 9000)
        except (TypeError, ValueError):
            return 9000

    def _set_template_vmid(self, vmid: int, captured_at: int = None):
        state = self._load_state()
        state["template_vmid"] = int(vmid)
        if captured_at is not None:
            state["captured_at"] = int(captured_at)
        else:
            state.setdefault("captured_at", int(time.time()))
        self._save_state(state)

    # ----------------------------------------------------------------- ssh
    def _ssh_cmd(self, command: str):
        return [
            "ssh",
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=8",
            "-p", str(self.ssh_port),
            self.ssh_host,
            command,
        ]

    def ssh(self, command: str, *, timeout: int = 60, check: bool = False) -> str:
        rc, out, err = run(self._ssh_cmd(command), timeout=timeout)
        if rc != 0:
            if check:
                raise BackendError(
                    f"ssh {self.ssh_host} failed ({rc}): {err.strip() or out.strip()}"
                )
            return ""
        return out.strip()

    def qm(self, *args, timeout: int = 120, allow_fail: bool = False) -> str:
        command = "qm " + " ".join(shlex.quote(str(a)) for a in args)
        rc, out, err = run(self._ssh_cmd(command), timeout=timeout)
        if rc != 0 and not allow_fail:
            raise BackendError(
                err.strip() or out.strip() or f"qm failed: {command}"
            )
        return out.strip()

    def reachable(self) -> bool:
        rc, _, _ = run(self._ssh_cmd("true"), timeout=15)
        return rc == 0

    # --------------------------------------------------------- batch probe
    def _snapshot(self) -> dict:
        """Read both VM states, their configs and the template config in one SSH call."""
        tpl = self.template_vmid
        script = (
            f"echo @@S110; qm status {self.perm_vmid} 2>&1 || true; "
            f"echo @@S111; qm status {self.temp_vmid} 2>&1 || true; "
            f"echo @@C110; qm config {self.perm_vmid} 2>&1 || true; "
            f"echo @@C111; qm config {self.temp_vmid} 2>&1 || true; "
            f"echo @@CT; qm config {tpl} 2>&1 || true"
        )
        out = self.ssh(script, timeout=30)
        if "@@S110" not in out:
            return None
        sections = {}
        current = None
        for line in out.splitlines():
            if line.startswith("@@"):
                current = line[2:].strip()
                sections[current] = []
            elif current is not None:
                sections[current].append(line)
        return {k: "\n".join(v) for k, v in sections.items()}

    @staticmethod
    def _parse_status(text: str) -> str:
        match = re.search(r"status:\s*(\w+)", text or "")
        return match.group(1).lower() if match else "none"

    @staticmethod
    def _map_status(raw: str) -> str:
        if raw == "running":
            return "running"
        if raw in ("paused", "suspended"):
            return "paused"
        if raw == "stopped":
            return "exited"
        if raw == "none":
            return "none"
        return raw

    # --------------------------------------------------------------- state
    def vm_exists(self, vmid: int) -> bool:
        rc, _, _ = run(self._ssh_cmd(f"qm status {int(vmid)}"), timeout=20)
        return rc == 0

    def vm_status_raw(self, vmid: int) -> str:
        try:
            out = self.qm("status", int(vmid), timeout=20)
        except BackendError:
            return "none"
        return self._parse_status(out)

    def main_status(self) -> str:
        return self._map_status(self.vm_status_raw(self.perm_vmid))

    def temp_status(self) -> str:
        return self._map_status(self.vm_status_raw(self.temp_vmid))

    def vm_is_template(self, vmid: int) -> bool:
        cfg = self.qm("config", int(vmid), allow_fail=True)
        return bool(re.search(r"^template:\s*1", cfg, re.M))

    # ------------------------------------------------------------ discover
    @staticmethod
    def _net0_mac_from_cfg(cfg: str) -> str:
        match = re.search(r"^net0:.*?=([0-9A-Fa-f:]{17})", cfg or "", re.M)
        return match.group(1).lower() if match else ""

    def _net0_mac(self, vmid: int) -> str:
        try:
            cfg = self.qm("config", int(vmid), allow_fail=True)
        except BackendError:
            return ""
        return self._net0_mac_from_cfg(cfg)

    def _agent_ip(self, vmid: int) -> str:
        out = self.ssh(f"qm guest cmd {int(vmid)} network-get-interfaces", timeout=20)
        if not out:
            return ""
        data = None
        start = out.find("[")
        if start == -1:
            start = out.find("{")
        if start != -1:
            try:
                data, _ = json.JSONDecoder().raw_decode(out[start:])
            except Exception:
                data = None
        if data is None:
            return ""

        candidates = []

        def walk(obj):
            if isinstance(obj, dict):
                if obj.get("ip-address-type") == "ipv4":
                    addr = str(obj.get("ip-address", ""))
                    if addr and not addr.startswith("127.") and not addr.startswith("169.254."):
                        candidates.append(addr)
                for value in obj.values():
                    walk(value)
            elif isinstance(obj, list):
                for value in obj:
                    walk(value)

        walk(data)
        for addr in candidates:
            if addr.startswith("192.168."):
                return addr
        for addr in candidates:
            if not addr.startswith("172.20."):
                return addr
        return candidates[0] if candidates else ""

    def _arp_ip(self, mac: str, active: bool = True) -> str:
        if not mac:
            return ""
        mac_l = mac.lower()
        out = self.ssh("ip -4 neigh show", timeout=15)
        for line in out.splitlines():
            parts = line.split()
            if len(parts) >= 5 and parts[4].lower() == mac_l:
                state = parts[-1].upper()
                if state not in ("FAILED", "INCOMPLETE"):
                    return parts[0]
        if not active:
            return ""
        now = time.monotonic()
        if now - self._last_sweep < SWEEP_MIN_INTERVAL:
            return ""
        self._last_sweep = now
        subnet = self.env.get("PVE_LAN_SUBNET", "192.168.1")
        nmap_out = self.ssh(
            f"nmap -sn -n -PR --max-retries 1 --host-timeout 3s {subnet}.0/24 2>/dev/null",
            timeout=40,
        )
        if nmap_out:
            ip = ""
            for line in nmap_out.splitlines():
                if line.startswith("Nmap scan report for "):
                    ip = line.split()[-1].strip("()")
                elif line.startswith("MAC Address:") and f" {mac_l}" in line.lower():
                    if ip:
                        return ip
        # Fallback when nmap is not installed: populate the neighbor table.
        self.ssh(
            f"for i in $(seq 1 254); do ping -c1 -W1 -q {subnet}.$i >/dev/null 2>&1 & done; wait",
            timeout=25,
        )
        out = self.ssh("ip -4 neigh show", timeout=15)
        for line in out.splitlines():
            parts = line.split()
            if len(parts) >= 5 and parts[4].lower() == mac_l:
                state = parts[-1].upper()
                if state not in ("FAILED", "INCOMPLETE"):
                    return parts[0]
        return ""

    def _cached_ip(self, vmid: int, mac: str) -> str:
        if not mac:
            return ""
        now = time.time()
        entry = self._ip_cache.get(vmid)
        if entry and entry.get("mac") == mac and entry.get("ip"):
            if now - float(entry.get("ts", 0)) < IP_CACHE_TTL:
                return str(entry["ip"])
        state = self._load_state()
        entry = (state.get("ips") or {}).get(str(vmid)) or {}
        if entry.get("mac") == mac and entry.get("ip"):
            if now - float(entry.get("ts", 0)) < IP_CACHE_TTL:
                self._ip_cache[vmid] = dict(entry)
                return str(entry["ip"])
        return ""

    def _store_ip(self, vmid: int, mac: str, ip: str):
        if not mac or not ip:
            return
        entry = {"mac": mac, "ip": ip, "ts": int(time.time())}
        self._ip_cache[vmid] = entry
        state = self._load_state()
        ips = state.get("ips")
        if not isinstance(ips, dict):
            ips = {}
        ips[str(vmid)] = entry
        state["ips"] = ips
        self._save_state(state)

    def _clear_ip(self, vmid: int):
        self._ip_cache.pop(vmid, None)
        state = self._load_state()
        ips = state.get("ips")
        if isinstance(ips, dict) and str(vmid) in ips:
            del ips[str(vmid)]
            state["ips"] = ips
            self._save_state(state)

    def configured_ip(self, which: str = "main") -> str:
        """Fixed per-VM IP from .env (no Proxmox/SSH discovery needed)."""
        key = "PVE_MAIN_IP" if which == "main" else "PVE_TEMP_IP"
        return (self.env.get(key) or "").strip()

    def _discover_ip(self, vmid: int, which: str, refresh: bool = False) -> str:
        override = self.configured_ip(which)
        if override:
            return override
        mac = self._net0_mac(vmid)
        if not mac:
            return ""
        if not refresh:
            cached = self._cached_ip(vmid, mac)
            if cached:
                return cached
        ip = self._agent_ip(vmid) or self._arp_ip(mac, active=True)
        if ip:
            self._store_ip(vmid, mac, ip)
        return ip

    def main_ip(self, refresh: bool = False) -> str:
        return self.configured_ip("main") or self._discover_ip(self.perm_vmid, "main", refresh)

    def temp_ip(self, refresh: bool = False) -> str:
        return self.configured_ip("temp") or self._discover_ip(self.temp_vmid, "temp", refresh)

    def session_ips(self):
        ips = set()
        for vmid, which in ((self.perm_vmid, "main"), (self.temp_vmid, "temp")):
            if self._map_status(self.vm_status_raw(vmid)) == "running":
                ip = self._discover_ip(vmid, which)
                if ip:
                    ips.add(ip)
        return ips

    # -------------------------------------------------------------- status
    @staticmethod
    def _golden_from_cfg(cfg: str, tpl: int, state: dict) -> dict:
        if not re.search(r"^template:\s*1", cfg or "", re.M):
            return {"present": False, "captured_at": 0, "iso": "", "copy_mode": ""}
        captured = int(state.get("captured_at", 0) or 0)
        if captured <= 0:
            match = re.search(r"^meta:.*?ctime=(\d+)", cfg or "", re.M)
            if match:
                captured = int(match.group(1))
        return {
            "present": True,
            "captured_at": captured,
            "iso": f"pve:{tpl}",
            "copy_mode": "linked-clone",
        }

    def _golden(self) -> dict:
        tpl = self.template_vmid
        cfg = self.qm("config", tpl, allow_fail=True)
        return self._golden_from_cfg(cfg, tpl, self._load_state())

    def status(self) -> dict:
        tpl = self.template_vmid
        snap = self._snapshot()
        if snap is None:
            return {
                "backend": self.name,
                "main": "none",
                "temp": "none",
                "available": False,
                "golden": {"present": False, "captured_at": 0, "iso": "", "copy_mode": ""},
                "main_ip": self.env.get("PVE_MAIN_IP", ""),
                "temp_ip": self.env.get("PVE_TEMP_IP", ""),
                "template_vmid": tpl,
                "perm_vmid": self.perm_vmid,
                "temp_vmid": self.temp_vmid,
            }
        main_raw = self._parse_status(snap.get("S110", ""))
        temp_raw = self._parse_status(snap.get("S111", ""))
        cfg110 = snap.get("C110", "")
        cfg111 = snap.get("C111", "")
        cfgt = snap.get("CT", "")
        state = self._load_state()
        main_mac = self._net0_mac_from_cfg(cfg110)
        temp_mac = self._net0_mac_from_cfg(cfg111)
        return {
            "backend": self.name,
            "main": self._map_status(main_raw),
            "temp": self._map_status(temp_raw),
            "available": True,
            "golden": self._golden_from_cfg(cfgt, tpl, state),
            "main_ip": self.env.get("PVE_MAIN_IP", "") or self._cached_ip(self.perm_vmid, main_mac),
            "temp_ip": self.env.get("PVE_TEMP_IP", "") or self._cached_ip(self.temp_vmid, temp_mac),
            "template_vmid": tpl,
            "perm_vmid": self.perm_vmid,
            "temp_vmid": self.temp_vmid,
        }

    # ------------------------------------------------------------- actions
    def pause_main(self):
        status = self.vm_status_raw(self.perm_vmid)
        if status != "running":
            raise BackendError(f"main VM is not running (status: {status})")
        self.qm("suspend", self.perm_vmid, timeout=60)

    def resume_main(self):
        status = self.vm_status_raw(self.perm_vmid)
        if status != "paused":
            raise BackendError(f"main VM is not paused (status: {status})")
        self.qm("resume", self.perm_vmid, timeout=60)

    def start_main(self):
        status = self.vm_status_raw(self.perm_vmid)
        if status == "paused":
            self.qm("resume", self.perm_vmid, timeout=60)
        elif status == "stopped":
            self.qm("start", self.perm_vmid, timeout=60)
        elif status == "running":
            return
        else:
            raise BackendError(f"cannot start main VM (status: {status})")

    def _wait_stopped(self, vmid: int, timeout: int) -> bool:
        deadline = time.monotonic() + max(1, timeout)
        while time.monotonic() < deadline:
            status = self.vm_status_raw(vmid)
            if status in ("stopped", "none"):
                return True
            time.sleep(2)
        return self.vm_status_raw(vmid) in ("stopped", "none")

    def _guest_shutdown(self, vmid: int, timeout: int) -> bool:
        """Run Windows' own shutdown via the guest agent (clean and prompt).

        ACPI power-button events depend on Windows power settings and can take
        longer than needed, while ``shutdown /s`` flushes disks and exits
        within seconds. Returns False when the agent is unavailable.
        """
        out = self.ssh(
            f'qm guest exec {int(vmid)} --synchronous 0 -- cmd.exe /c "shutdown /s /t 0 /f"',
            timeout=20,
        )
        if not out or '"pid"' not in out:
            return False
        return self._wait_stopped(vmid, timeout)

    def _stop_vm(self, vmid: int, timeout: int = 120):
        status = self.vm_status_raw(vmid)
        if status == "paused":
            self.qm("resume", vmid, allow_fail=True, timeout=60)
            status = self.vm_status_raw(vmid)
        if status not in ("running", "paused"):
            return
        if self._guest_shutdown(vmid, timeout=max(10, timeout - 20)):
            return
        if self.vm_status_raw(vmid) in ("running", "paused"):
            # Fallback: ACPI shutdown with forced stop after the timeout.
            self.qm(
                "shutdown", vmid,
                "--timeout", "20", "--forceStop", "1",
                timeout=80, allow_fail=True,
            )

    def stop_main(self, timeout: int = 120):
        status = self.vm_status_raw(self.perm_vmid)
        if status == "none":
            return
        self._stop_vm(self.perm_vmid, timeout=timeout)
        # Clear the cached IP so the next start resolves a fresh lease.
        if self.vm_status_raw(self.perm_vmid) in ("stopped", "none"):
            self._clear_ip(self.perm_vmid)

    def stop_temp(self, timeout: int = 60, destroy: bool = True):
        status = self.vm_status_raw(self.temp_vmid)
        if status == "none":
            self._clear_ip(self.temp_vmid)
            return
        self._stop_vm(self.temp_vmid, timeout=timeout)
        if destroy:
            self.qm(
                "destroy", self.temp_vmid,
                "--purge", "1", "--destroy-unreferenced-disks", "1",
                timeout=180, allow_fail=True,
            )
            self._clear_ip(self.temp_vmid)

    def _ensure_main_stopped_for_temp(self):
        status = self.vm_status_raw(self.perm_vmid)
        if status in ("running", "paused"):
            raise BackendError(
                "main VM is running (exclusive mode); stop it first: ./setup.fish down"
            )

    def _ensure_temp_stopped_for_main(self):
        status = self.vm_status_raw(self.temp_vmid)
        if status in ("running", "paused"):
            raise BackendError(
                "disposable VM is running (exclusive mode); stop it first: ./setup.fish temp-down"
            )

    def up(self):
        self._ensure_temp_stopped_for_main()
        if not self.vm_is_template(self.template_vmid):
            raise BackendError(f"golden template VM {self.template_vmid} not found")
        if not self.vm_exists(self.perm_vmid):
            self.qm(
                "clone", self.template_vmid, self.perm_vmid,
                "--name", "winapps", "--full", "1",
                timeout=600,
            )
        self.start_main()
        return self.wait_rdp("main", timeout=240)

    def down(self):
        self.stop_main()

    def temp_up(self, force: bool = False):
        self._ensure_main_stopped_for_temp()
        if not self.vm_is_template(self.template_vmid):
            raise BackendError(f"golden template VM {self.template_vmid} not found")
        if self.vm_exists(self.temp_vmid):
            self.stop_temp(destroy=True)
        self._clear_ip(self.temp_vmid)
        self.qm(
            "clone", self.template_vmid, self.temp_vmid,
            "--name", "winapps-temp", "--full", "0",
            timeout=180,
        )
        self._clear_ip(self.temp_vmid)
        self.qm("start", self.temp_vmid, timeout=60)
        return self.wait_rdp("temp", timeout=240)

    def temp_down(self):
        self.stop_temp(destroy=True)

    def temp_snapshot(self):
        """Promote the current disposable VM to a fresh golden template."""
        if not self.vm_exists(self.temp_vmid):
            raise BackendError("disposable VM does not exist")
        self.stop_temp(timeout=120, destroy=False)
        # qm shutdown is synchronous, but guard against a slow/forced stop.
        for _ in range(30):
            if self.vm_status_raw(self.temp_vmid) == "stopped":
                break
            time.sleep(2)
        if self.vm_status_raw(self.temp_vmid) != "stopped":
            self.qm("stop", self.temp_vmid, timeout=60, allow_fail=True)
            time.sleep(2)
        old_template = self.template_vmid
        candidates = [
            int(x) for x in self.env.get("PVE_TEMPLATE_IDS", "9000,9001").split(",") if x.strip()
        ]
        new_template = next((x for x in candidates if x != old_template), old_template + 1)
        if self.vm_exists(new_template):
            self.qm(
                "destroy", new_template,
                "--purge", "1", "--destroy-unreferenced-disks", "1",
                timeout=180, allow_fail=True,
            )
        self.qm(
            "clone", self.temp_vmid, new_template,
            "--name", "winapps-golden", "--full", "1", "--storage", "local-lvm",
            timeout=600,
        )
        self.qm("template", new_template, timeout=60)
        # Temp is a linked clone of the old template; remove it before the old template.
        self.qm(
            "destroy", self.temp_vmid,
            "--purge", "1", "--destroy-unreferenced-disks", "1",
            timeout=180, allow_fail=True,
        )
        self._clear_ip(self.temp_vmid)
        if old_template != new_template and self.vm_exists(old_template):
            self.qm(
                "destroy", old_template,
                "--purge", "1", "--destroy-unreferenced-disks", "1",
                timeout=180, allow_fail=True,
            )
        self._set_template_vmid(new_template, int(time.time()))
        return new_template

    # --------------------------------------------------------------- misc
    def wait_rdp(self, which: str = "main", timeout: int = 240) -> bool:
        ip = self.configured_ip(which)
        if ip:
            return _wait_rdp(ip, 3389, timeout)
        vmid = self.perm_vmid if which == "main" else self.temp_vmid
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            remaining = deadline - time.monotonic()
            ip = self._discover_ip(vmid, which, refresh=True)
            if ip and _wait_rdp(ip, 3389, min(5, max(1, int(remaining)))):
                return True
            if not ip:
                time.sleep(2)
        return False

    def _host_ip(self) -> str:
        ip = self.env.get("PVE_HOST_IP", "").strip()
        if ip:
            return ip
        if re.match(r"^\d+\.\d+\.\d+\.\d+$", self.ssh_host):
            return self.ssh_host
        rc, out, _ = run(["ssh", "-G", self.ssh_host], timeout=5)
        if rc == 0:
            match = re.search(r"^hostname\s+(\S+)", out, re.M)
            if match:
                return match.group(1)
        return self.ssh_host

    def web_url(self, which: str = "main") -> str:
        override = self.env.get("PVE_WEB_URL", "").strip()
        if override:
            return override
        return f"https://{self._host_ip()}:8006/"


RDP_PROBE_PAYLOAD = bytes.fromhex("030000130ee000000000000100080003000000")
RDP_PROBE_TIMEOUT = 0.4
RDP_PROBE_INTERVAL = 0.25


def rdp_probe(host: str, port: int, timeout: float = RDP_PROBE_TIMEOUT) -> bool:
    """One real RDP protocol probe (TPKT + X.224 handshake)."""
    sock = socket.socket()
    sock.settimeout(timeout)
    try:
        sock.connect((host, int(port)))
        sock.send(RDP_PROBE_PAYLOAD)
        resp = sock.recv(1024)
        return len(resp) >= 4 and resp[0] == 3
    except OSError:
        return False
    finally:
        try:
            sock.close()
        except OSError:
            pass


def _wait_rdp(host: str, port: int, timeout: int = 60) -> bool:
    """Wait for a real RDP protocol response (TPKT + X.224 handshake)."""
    deadline = time.monotonic() + timeout
    while True:
        if rdp_probe(host, port):
            return True
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return False
        time.sleep(min(RDP_PROBE_INTERVAL, remaining))


def get_backend(env=None):
    if env is None:
        env = load_env()
    kind = (env.get("WINAPPS_BACKEND") or "local").strip().lower()
    if kind == "proxmox":
        return ProxmoxBackend(env)
    return LocalBackend(env)


# --------------------------------------------------------------------------
# CLI helpers used by setup.fish, the daemon and the bar widget
# --------------------------------------------------------------------------
def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    env = load_env()
    backend = get_backend(env)

    if not argv:
        print("usage: winapps_backend.py <status|action|ip|web|logs|session-ips> [args]")
        return 2

    cmd = argv[0]
    if cmd == "status":
        data = backend.status()
        if "--json" in argv[1:]:
            print(json.dumps(data))
        else:
            print(f"backend: {data['backend']}")
            print(f"main: {data['main']}")
            print(f"temp: {data['temp']}")
            print(f"golden: {data['golden']}")
            print(f"available: {data['available']}")
            if data.get("main_ip"):
                print(f"main_ip: {data['main_ip']}")
            if data.get("temp_ip"):
                print(f"temp_ip: {data['temp_ip']}")
        return 0

    if cmd == "ip":
        which = argv[1] if len(argv) > 1 else "main"
        ip = backend.main_ip(refresh=True) if which == "main" else backend.temp_ip(refresh=True)
        if not ip:
            print("", end="")
            return 1
        print(ip)
        return 0

    if cmd == "action":
        action = argv[1] if len(argv) > 1 else ""
        try:
            if action == "stop-main":
                backend.stop_main()
            elif action == "stop-temp":
                backend.stop_temp()
            elif action == "pause-main":
                backend.pause_main()
            elif action == "resume-main":
                backend.resume_main()
            elif action == "start-main":
                if isinstance(backend, ProxmoxBackend):
                    backend.up()
                else:
                    run(["docker", "compose", "-f", str(BASE_DIR / "compose.yml"), "up", "-d"], cwd=str(BASE_DIR))
            else:
                print(f"unknown action: {action}", file=sys.stderr)
                return 2
        except BackendError as exc:
            print(str(exc), file=sys.stderr)
            return 1
        return 0

    if cmd == "web":
        which = argv[1] if len(argv) > 1 else "main"
        url = backend.web_url(which)
        subprocess.run(["xdg-open", url], check=False)
        return 0

    if cmd == "logs":
        which = argv[1] if len(argv) > 1 else "main"
        if backend.name == "local":
            container = backend.main_container if which == "main" else backend.temp_container
            return subprocess.run(["docker", "logs", "-f", "--tail", "100", container]).returncode
        vmid = backend.perm_vmid if which == "main" else backend.temp_vmid
        status = backend.vm_status_raw(vmid)
        print(f"VM {vmid} status: {status}")
        print("--- qm config ---")
        print(backend.qm("config", vmid, allow_fail=True))
        return 0

    if cmd == "session-ips":
        print(json.dumps(sorted(backend.session_ips())))
        return 0

    print(f"unknown command: {cmd}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
