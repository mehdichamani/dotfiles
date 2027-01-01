#!/usr/bin/env python3
"""Interactive first-run configuration for WinApps.

This wizard is the only supported place that asks for machine-local settings.
Runtime commands read the selected backend and its fixed targets directly from
the local ``.env`` file, so Docker and Proxmox never need runtime discovery or
backend-specific prompts.
"""

import ipaddress
import os
import subprocess
import sys
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent
ENV_FILE = BASE_DIR / ".env"

BACKEND_ALIASES = {
    "1": "local",
    "local": "local",
    "docker": "local",
    "2": "proxmox",
    "proxmox": "proxmox",
    "pve": "proxmox",
}


class PromptError(Exception):
    pass


def normalize_backend(value):
    return BACKEND_ALIASES.get((value or "").strip().lower())


def read_env_file(path):
    data = {}
    try:
        lines = Path(path).read_text(encoding="utf-8").splitlines()
    except OSError:
        return data
    for raw in lines:
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        data[key.strip()] = value
    return data


def update_env_file(path, updates):
    """Update keys while preserving comments, secrets and unrelated settings."""
    path = Path(path)
    for key, value in updates.items():
        if not key or any(ch in key for ch in "=\r\n"):
            raise ValueError(f"invalid env key: {key!r}")
        if "\n" in str(value) or "\r" in str(value):
            raise ValueError(f"invalid env value for {key}")

    try:
        old_lines = path.read_text(encoding="utf-8").splitlines()
    except OSError:
        old_lines = []

    written = set()
    new_lines = []
    for raw in old_lines:
        stripped = raw.strip()
        if stripped and not stripped.startswith("#") and "=" in stripped:
            key = stripped.split("=", 1)[0].strip()
            if key in updates:
                if key in written:
                    continue
                new_lines.append(f"{key}={updates[key]}")
                written.add(key)
                continue
        new_lines.append(raw)
    for key, value in updates.items():
        if key not in written:
            new_lines.append(f"{key}={value}")

    text = "\n".join(new_lines).rstrip("\n") + "\n"
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    try:
        tmp.write_text(text, encoding="utf-8")
        tmp.chmod(0o600)
        os.replace(tmp, path)
        path.chmod(0o600)
    finally:
        try:
            tmp.unlink()
        except OSError:
            pass


def _ask(input_fn, output_fn, label, default=""):
    suffix = f" [{default}]" if default else ""
    try:
        reply = input_fn(f"{label}{suffix}: ")
    except EOFError as exc:
        raise PromptError(
            f"No input received for {label}. Run './setup.fish init' in a terminal."
        ) from exc
    reply = (reply or "").strip()
    return reply if reply else str(default)


def _ask_validated(input_fn, output_fn, label, default, validator, hint, attempts=3):
    for _ in range(attempts):
        value = _ask(input_fn, output_fn, label, default)
        if validator(value):
            return value
        output_fn(f"[ERROR] {hint}")
    raise PromptError(f"Could not get a valid value for {label} after {attempts} attempts.")


def _is_file(path):
    return Path(path).is_file()


def _is_dir(path):
    return Path(path).is_dir()


def _is_nonempty(value):
    return bool(value.strip())


def _is_port(value):
    try:
        return 1 <= int(value) <= 65535
    except (TypeError, ValueError):
        return False


def _is_vmid(value):
    try:
        return 1 <= int(value) <= 999999999
    except (TypeError, ValueError):
        return False


def _is_ipv4(value):
    try:
        ipaddress.IPv4Address(value)
        return True
    except (ipaddress.AddressValueError, ValueError):
        return False


def _is_optional_ipv4(value):
    return value == "" or _is_ipv4(value)


def _is_ipv4_network(value):
    try:
        net = ipaddress.IPv4Network(value, strict=False)
    except (ipaddress.AddressValueError, ipaddress.NetmaskValueError, ValueError):
        return False
    return net.prefixlen <= 30


def _is_ipv4_in_network(value, network):
    if not _is_ipv4(value):
        return False
    return ipaddress.IPv4Address(value) in network


def _is_lan_range(value, network):
    if not _is_ipv4_network(value):
        return False
    net = ipaddress.IPv4Network(value, strict=False)
    if net.subnet_of(network) is False:
        return False
    return net.num_addresses >= 4


def _suggest_ip_range(subnet):
    net = subnet if isinstance(subnet, ipaddress.IPv4Network) else ipaddress.IPv4Network(subnet, strict=False)
    if net.prefixlen >= 30:
        return str(net)
    base = int(net.broadcast_address) - 3
    return str(ipaddress.IPv4Network((base, 30), strict=False))


def _detect_lan_settings():
    """Best-effort defaults from the current default route (no network calls)."""
    settings = {
        "network": "winapps-lan",
        "parent": "",
        "subnet": "192.168.0.0/24",
        "gateway": "192.168.0.1",
        "ip_range": "192.168.0.252/30",
    }
    try:
        route = subprocess.run(
            ["ip", "-o", "-4", "route", "show", "default"],
            capture_output=True, text=True, timeout=3, check=False,
        )
        parts = route.stdout.split()
        dev = parts[parts.index("dev") + 1] if "dev" in parts else ""
        gateway = parts[parts.index("via") + 1] if "via" in parts else ""
        if not dev:
            return settings
        parent = dev
        try:
            for entry in os.listdir(f"/sys/class/net/{dev}"):
                if entry.startswith("lower_"):
                    parent = entry[len("lower_"):]
                    break
        except OSError:
            pass
        settings["parent"] = parent
        addr = subprocess.run(
            ["ip", "-o", "-4", "addr", "show", "dev", dev],
            capture_output=True, text=True, timeout=3, check=False,
        )
        tokens = addr.stdout.split()
        prefix = tokens[tokens.index("inet") + 1] if "inet" in tokens else ""
        if prefix:
            iface = ipaddress.IPv4Interface(prefix)
            settings["subnet"] = str(iface.network)
            settings["ip_range"] = _suggest_ip_range(iface.network)
            if not gateway:
                gateway = str(next(iface.network.hosts(), ""))
        if gateway and _is_ipv4(gateway):
            settings["gateway"] = gateway
    except Exception:
        pass
    return settings


def _is_template_ids(value):
    parts = [part.strip() for part in value.split(",") if part.strip()]
    return bool(parts) and all(_is_vmid(part) for part in parts)


def _ask_backend(existing, input_fn, output_fn):
    current = normalize_backend(existing.get("WINAPPS_BACKEND", "")) or "local"
    default_choice = "1" if current == "local" else "2"
    output_fn("")
    output_fn("Select backend:")
    output_fn("  1) Docker (local container)")
    output_fn("  2) Proxmox VE (VM over SSH)")
    choice = _ask_validated(
        input_fn,
        output_fn,
        "Backend [1/2]",
        default_choice,
        lambda value: normalize_backend(value) is not None,
        "Choose 1 for Docker or 2 for Proxmox (or 'local'/'proxmox').",
    )
    return normalize_backend(choice)


def run_init(
    env_path=ENV_FILE,
    input_fn=input,
    output_fn=print,
    temp_env_path=None,
):
    env_path = Path(env_path)
    temp_env_path = Path(temp_env_path) if temp_env_path else env_path.parent / "temp.env"
    existing = read_env_file(env_path)

    output_fn("WinApps initial setup (machine-local configuration)")
    backend = _ask_backend(existing, input_fn, output_fn)
    updates = {}

    if backend == "local":
        iso = _ask_validated(
            input_fn,
            output_fn,
            "Main Windows ISO path",
            existing.get("WINAPPS_ISO_PATH", ""),
            _is_file,
            "File not found.",
        )
        temp_iso = _ask_validated(
            input_fn,
            output_fn,
            "Disposable (temp) Windows ISO path",
            existing.get("WINAPPS_TEMP_ISO_PATH", ""),
            _is_file,
            "File not found.",
        )
        programs = _ask_validated(
            input_fn,
            output_fn,
            "Programs directory path",
            existing.get("WINAPPS_PROGRAMS_DIR", ""),
            _is_dir,
            "Directory not found.",
        )
        detected = _detect_lan_settings()
        parent = _ask_validated(
            input_fn,
            output_fn,
            "LAN parent interface (physical NIC, e.g. eno1)",
            existing.get("WINAPPS_LAN_PARENT", "") or detected["parent"],
            _is_nonempty,
            "A network interface name is required.",
        )
        subnet = _ask_validated(
            input_fn,
            output_fn,
            "LAN subnet (CIDR, e.g. 192.168.0.0/24)",
            existing.get("WINAPPS_LAN_SUBNET", "") or detected["subnet"],
            _is_ipv4_network,
            "Enter a valid IPv4 network with at least two usable addresses.",
        )
        subnet_net = ipaddress.IPv4Network(subnet, strict=False)
        gateway = _ask_validated(
            input_fn,
            output_fn,
            "LAN gateway",
            existing.get("WINAPPS_LAN_GATEWAY", "") or detected["gateway"],
            lambda value: _is_ipv4_in_network(value, subnet_net),
            "Enter a valid IPv4 address inside the LAN subnet.",
        )
        ip_range = _ask_validated(
            input_fn,
            output_fn,
            "Docker static IP range (CIDR outside router DHCP pool)",
            existing.get("WINAPPS_LAN_IP_RANGE", "") or _suggest_ip_range(subnet_net),
            lambda value: _is_lan_range(value, subnet_net),
            "Enter a valid IPv4 range inside the LAN subnet with at least two addresses.",
        )
        range_net = ipaddress.IPv4Network(ip_range, strict=False)
        range_hosts = list(range_net.hosts())
        main_container_ip = str(range_hosts[0])
        temp_container_ip = str(range_hosts[1])
        updates.update(
            {
                "WINAPPS_BACKEND": "local",
                "WINAPPS_ISO_PATH": iso,
                "WINAPPS_TEMP_ISO_PATH": temp_iso,
                "WINAPPS_PROGRAMS_DIR": programs,
                "WINAPPS_LAN_NETWORK": existing.get("WINAPPS_LAN_NETWORK", "winapps-lan"),
                "WINAPPS_LAN_PARENT": parent,
                "WINAPPS_LAN_SUBNET": str(subnet_net),
                "WINAPPS_LAN_GATEWAY": gateway,
                "WINAPPS_LAN_IP_RANGE": str(range_net),
                "WINAPPS_MAIN_CONTAINER_IP": main_container_ip,
                "WINAPPS_TEMP_CONTAINER_IP": temp_container_ip,
                "WINAPPS_MAIN_MAC": existing.get("WINAPPS_MAIN_MAC", "02:AA:BB:CC:DD:01"),
                "WINAPPS_TEMP_MAC": existing.get("WINAPPS_TEMP_MAC", "02:AA:BB:CC:DD:02"),
            }
        )
    else:
        ssh_host = _ask_validated(
            input_fn,
            output_fn,
            "Proxmox SSH host/alias",
            existing.get("PVE_SSH_HOST", "proxmox"),
            _is_nonempty,
            "A value is required.",
        )
        ssh_port = _ask_validated(
            input_fn,
            output_fn,
            "Proxmox SSH port",
            existing.get("PVE_SSH_PORT", "22"),
            _is_port,
            "Enter a port between 1 and 65535.",
        )
        perm_vmid = _ask_validated(
            input_fn,
            output_fn,
            "Main VM ID",
            existing.get("PVE_PERM_VMID", "110"),
            _is_vmid,
            "Enter a positive numeric VM ID.",
        )
        main_ip = _ask_validated(
            input_fn,
            output_fn,
            "Main VM fixed IP (reserved in router)",
            existing.get("PVE_MAIN_IP", ""),
            _is_ipv4,
            "Enter a valid IPv4 address, for example 192.168.1.91.",
        )
        temp_vmid = _ask_validated(
            input_fn,
            output_fn,
            "Disposable VM ID",
            existing.get("PVE_TEMP_VMID", "111"),
            _is_vmid,
            "Enter a positive numeric VM ID.",
        )
        temp_ip = _ask_validated(
            input_fn,
            output_fn,
            "Disposable VM fixed IP (optional)",
            existing.get("PVE_TEMP_IP", ""),
            _is_optional_ipv4,
            "Enter a valid IPv4 address or leave empty.",
        )
        template_ids = _ask_validated(
            input_fn,
            output_fn,
            "Golden template VM IDs (comma-separated)",
            existing.get("PVE_TEMPLATE_IDS", "9000,9001"),
            _is_template_ids,
            "Enter numeric VM IDs separated by commas.",
        )
        windows_iso = _ask_validated(
            input_fn,
            output_fn,
            "Windows install ISO path (tiny11)",
            existing.get("WINAPPS_ISO_PATH", ""),
            _is_file,
            "File not found.",
        )
        virtio_iso = _ask_validated(
            input_fn,
            output_fn,
            "VirtIO Win ISO path",
            existing.get("WINAPPS_VIRTIO_ISO", ""),
            _is_file,
            "File not found.",
        )
        openssh_zip = _ask_validated(
            input_fn,
            output_fn,
            "OpenSSH-Win64.zip path",
            existing.get("WINAPPS_OPENSSH_ZIP", ""),
            _is_file,
            "File not found.",
        )
        updates.update(
            {
                "WINAPPS_BACKEND": "proxmox",
                "PVE_SSH_HOST": ssh_host,
                "PVE_SSH_PORT": ssh_port,
                "PVE_PERM_VMID": perm_vmid,
                "PVE_MAIN_IP": main_ip,
                "PVE_TEMP_VMID": temp_vmid,
                "PVE_TEMP_IP": temp_ip,
                "PVE_TEMPLATE_IDS": template_ids,
                "WINAPPS_ISO_PATH": windows_iso,
                "WINAPPS_VIRTIO_ISO": virtio_iso,
                "WINAPPS_OPENSSH_ZIP": openssh_zip,
            }
        )

    current_user = (
        existing.get("WINAPPS_USERNAME")
        or existing.get("USERNAME")
        or os.environ.get("USER", "")
    )
    needs_user = (
        not existing.get("WINAPPS_USERNAME")
        or not existing.get("USERNAME")
        or not existing.get("PASSWORD")
        or not temp_env_path.exists()
    )
    if needs_user:
        username = _ask_validated(
            input_fn,
            output_fn,
            "Windows username",
            current_user,
            _is_nonempty,
            "A username is required.",
        )
        updates["WINAPPS_USERNAME"] = username

    update_env_file(env_path, updates)
    output_fn("")
    output_fn(f"[SUCCESS] Configuration written to {env_path} (mode 600, kept outside git).")
    if backend == "proxmox":
        output_fn(
            f"[SUCCESS] Proxmox runtime target: VM {updates['PVE_PERM_VMID']} -> "
            f"{updates['PVE_MAIN_IP']} via ssh {updates['PVE_SSH_HOST']}."
        )
    else:
        output_fn(
            "[SUCCESS] Docker runtime configured for local LAN containers "
            f"(network {updates['WINAPPS_LAN_NETWORK']}, parent {updates['WINAPPS_LAN_PARENT']})."
        )
    return 0


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv and argv[0] in ("-h", "--help"):
        print("usage: winapps_config.py init")
        return 0
    if not argv or argv[0] in ("init", "configure", "setup-env"):
        try:
            return run_init()
        except PromptError as exc:
            print(f"[ERROR] {exc}", file=sys.stderr)
            return 1
        except (ValueError, OSError) as exc:
            print(f"[ERROR] Could not write configuration: {exc}", file=sys.stderr)
            return 1
    print(f"unknown command: {argv[0]}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
