#!/usr/bin/env python3
"""sm — Unified SSH & Secrets Vault Manager.

Commands
  push | send     Encrypt and upload local ~/.ssh to the cloud vault
  pull | get      Download a cloud snapshot, show the diff and apply it
  sync [peer]     P2P sync ~/.ssh with mesh peers from devices.toml
  status          Compare local ~/.ssh with the latest cloud snapshot
  history         List cloud snapshot versions
  purge           Delete all historical cloud snapshots
  rekey           Re-encrypt the vault with a new master passphrase
  backup          List local backups of ~/.ssh
  restore [x]     Restore a local backup (name, index or 'latest')
  undo            Undo the last write (restore the newest backup)
  doctor          Check dependencies, paths, permissions and connectivity
  link            Create project symlinks from a vault-side manifest
  add-link        Move a project file/dir into the vault and link it back

The core is this single Python file; the fish/PowerShell wrappers only call it.
"""

from __future__ import annotations

import argparse
import datetime
import errno
import fnmatch
import getpass
import hashlib
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path, PurePosixPath
from typing import Any, Dict, List, Optional, Tuple

VERSION = "0.4.0"
DEFAULT_VAULT_URL = "https://ssh.ajbv.ir"

# Terminal colors
BOLD = "\033[1m"
GREEN = "\033[0;32m"
YELLOW = "\033[0;33m"
CYAN = "\033[0;36m"
RED = "\033[0;31m"
MAGENTA = "\033[0;35m"
DIM = "\033[2m"
RESET = "\033[0m"

IGNORE_PATTERNS = {
    "known_hosts",
    "known_hosts.old",
    ".DS_Store",
    ".git",
    "authorized_keys.old",
}

# Dependencies per operation.
DEPS_CLOUD = ("tar", "age")
DEPS_SYNC = ("tar",)


# ==============================================================================
# PATHS & ENVIRONMENT
# ==============================================================================


@dataclass(frozen=True)
class Paths:
    """All filesystem locations used by sm, resolved in one place."""

    root: Optional[Path]
    ssh_dir: Path
    state_dir: Path
    name_file: Path
    devices_repo: Optional[Path]

    @property
    def sandbox(self) -> bool:
        return self.root is not None


def build_paths(root_arg: Optional[str]) -> Paths:
    raw_root = root_arg or os.environ.get("SM_ROOT") or ""
    if raw_root:
        root = Path(raw_root).expanduser().resolve()
        return Paths(
            root=root,
            ssh_dir=root / ".ssh",
            state_dir=root / "state",
            name_file=root / "name",
            devices_repo=None,
        )

    home = Path.home()
    state_home = Path(os.environ.get("XDG_STATE_HOME") or home / ".local" / "state")
    return Paths(
        root=None,
        ssh_dir=home / ".ssh",
        state_dir=state_home / "sm",
        name_file=home / ".config" / "name",
        devices_repo=home / ".local" / "share" / "chezmoi" / "dot_ssh" / "devices.toml",
    )


def get_current_host_name(name_file: Path) -> str:
    """Read the device name from ~/.config/name, falling back to the hostname."""
    try:
        if name_file.is_file():
            value = name_file.read_text(encoding="utf-8").strip()
            if value:
                return value
    except Exception:
        pass
    return socket.gethostname().split(".")[0]


def get_devices_toml_path(paths: Paths) -> Path:
    live = paths.ssh_dir / "devices.toml"
    if live.is_file():
        return live
    if paths.devices_repo and paths.devices_repo.is_file():
        return paths.devices_repo
    return live


def load_devices(paths: Paths) -> Dict[str, Any]:
    path = get_devices_toml_path(paths)
    if not path.is_file():
        return {}
    try:
        import tomllib

        with open(path, "rb") as fh:
            return tomllib.load(fh).get("devices", {})
    except Exception as exc:
        print(f"{YELLOW}⚠️  Error loading {path}: {exc}{RESET}", file=sys.stderr)
        return {}


def load_vault_config(paths: Paths) -> Tuple[str, Optional[str], bool]:
    """Return (vault_url, sync_token, vault_url_is_explicit).

    Explicit means the URL came from SM_VAULT_URL or the vault env file rather
    than the built-in default. Sandbox pushes require an explicit URL.
    """
    vault_url = os.environ.get("SM_VAULT_URL", "").strip() or DEFAULT_VAULT_URL
    explicit = bool(os.environ.get("SM_VAULT_URL", "").strip())
    sync_token = os.environ.get("SM_SYNC_TOKEN", "").strip() or None

    env_file = paths.ssh_dir / "secrets" / "cf-ssh-sync.env"
    if env_file.is_file():
        try:
            for line in env_file.read_text(encoding="utf-8").splitlines():
                line = line.strip()
                if line.startswith("VAULT_URL="):
                    value = line.split("=", 1)[1].strip().strip('"').strip("'")
                    if value:
                        vault_url = value
                        explicit = True
                elif line.startswith("SYNC_TOKEN="):
                    value = line.split("=", 1)[1].strip().strip('"').strip("'")
                    if value:
                        sync_token = value
        except Exception:
            pass
    return vault_url, sync_token, explicit


# ==============================================================================
# DEPENDENCIES & GUARDS
# ==============================================================================


def install_hint(name: str) -> str:
    """Return a platform-appropriate install command for a missing dependency."""
    prefix = os.environ.get("PREFIX", "")
    if "com.termux" in prefix:
        pkg = name
        return f"pkg install {pkg}"
    if shutil.which("pacman"):
        return f"sudo pacman -S {name}"
    if shutil.which("apt"):
        return f"sudo apt install {name}"
    if shutil.which("dnf"):
        return f"sudo dnf install {name}"
    if os.name == "nt":
        return "winget install FiloSottile.age" if name == "age" else f"install {name} on Windows"
    return f"install {name} with your system package manager"


def require_deps(*names: str) -> None:
    missing = [name for name in names if shutil.which(name) is None]
    if not missing:
        return
    print(f"\n{RED}{BOLD}❌ Missing prerequisite:{RESET}", file=sys.stderr)
    for name in missing:
        print(f"   {RED}•{RESET} {name}  →  {BOLD}{install_hint(name)}{RESET}", file=sys.stderr)
    print(f"\n{DIM}Run the same command again after installing.{RESET}\n", file=sys.stderr)
    sys.exit(127)


def require_tty(reason: str) -> None:
    if not sys.stdin.isatty():
        print(
            f"{RED}❌ {reason} needs an interactive terminal.{RESET}\n"
            f"{DIM}This command asks for a passphrase; run it from an interactive shell.{RESET}",
            file=sys.stderr,
        )
        sys.exit(1)


# ==============================================================================
# ARCHIVE SAFETY
# ==============================================================================


def _unsafe_member(name: str) -> bool:
    member = PurePosixPath(name.replace("\\", "/"))
    if member.is_absolute():
        return True
    return ".." in member.parts


def validate_tar_members(path: Path, gzipped: bool) -> Optional[str]:
    """Return the first unsafe member name, or None if the archive is safe."""
    cmd = ["tar", "-tzf" if gzipped else "-tf", str(path)]
    try:
        result = subprocess.run(cmd, capture_output=True, text=True)
    except Exception:
        return None
    if result.returncode != 0:
        return None
    for line in result.stdout.splitlines():
        if line.strip() and _unsafe_member(line.strip()):
            return line.strip()
    return None


# ==============================================================================
# LOCAL DIRECTORY HELPERS
# ==============================================================================


def should_ignore(rel_path: str) -> bool:
    name = Path(rel_path).name
    if name in IGNORE_PATTERNS or name.endswith(".tmp") or name.endswith(".swp"):
        return True
    return False


def get_dir_file_hashes(base_dir: Path) -> Dict[str, str]:
    """Recursively compute SHA256 of every relevant file in base_dir."""
    hashes: Dict[str, str] = {}
    if not base_dir.exists():
        return hashes
    for root, _, files in os.walk(base_dir):
        for name in files:
            full = Path(root) / name
            rel = str(full.relative_to(base_dir))
            if should_ignore(rel):
                continue
            try:
                hashes[rel] = hashlib.sha256(full.read_bytes()).hexdigest()
            except Exception as exc:
                print(f"{YELLOW}⚠️  Could not read {rel}: {exc}{RESET}", file=sys.stderr)
    return hashes


def apply_permissions(ssh_dir: Path) -> None:
    """700 for directories, 600 for secrets/keys and 644 for public keys."""
    try:
        ssh_dir.chmod(0o700)
        for root, dirs, files in os.walk(ssh_dir):
            for name in dirs:
                (Path(root) / name).chmod(0o700)
            for name in files:
                target = Path(root) / name
                target.chmod(0o644 if target.suffix == ".pub" else 0o600)
    except Exception as exc:
        print(f"{YELLOW}⚠️  Notice applying permissions: {exc}{RESET}")


# ==============================================================================
# LOCAL BACKUPS (safety net for every write into ~/.ssh)
# ==============================================================================

BACKUP_KEEP = 10


def _stamp() -> str:
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def _ensure_state(state_dir: Path) -> None:
    state_dir.mkdir(parents=True, exist_ok=True)
    try:
        state_dir.chmod(0o700)
    except Exception:
        pass


def create_backup(paths: Paths, reason: str) -> Optional[Path]:
    """Snapshot the whole ssh dir into state/backups and prune old copies."""
    if not paths.ssh_dir.is_dir():
        return None
    backup_dir = paths.state_dir / "backups"
    _ensure_state(paths.state_dir)
    backup_dir.mkdir(parents=True, exist_ok=True)
    try:
        backup_dir.chmod(0o700)
    except Exception:
        pass

    dest = backup_dir / f"{_stamp()}-{reason}.tar.gz"
    result = subprocess.run(
        ["tar", "--warning=no-file-changed", "--exclude=.git", "-czf", str(dest),
         "-C", str(paths.ssh_dir), "."],
        capture_output=True, text=True,
    )
    if result.returncode != 0:
        print(f"{YELLOW}⚠️  Backup failed: {result.stderr.strip()}{RESET}", file=sys.stderr)
        if dest.exists():
            dest.unlink()
        return None
    try:
        dest.chmod(0o600)
    except Exception:
        pass
    print(f"{DIM}🗂  backup: {dest.name}{RESET}")

    old = sorted(backup_dir.glob("*.tar.gz"), key=lambda p: p.stat().st_mtime)
    for stale in old[:-BACKUP_KEEP]:
        try:
            stale.unlink()
        except Exception:
            pass
    return dest


def list_backups(state_dir: Path) -> List[Path]:
    backup_dir = state_dir / "backups"
    if not backup_dir.is_dir():
        return []
    return sorted(backup_dir.glob("*.tar.gz"), key=lambda p: p.stat().st_mtime)


def _resolve_backup(state_dir: Path, target: str) -> Optional[Path]:
    backups = list_backups(state_dir)
    if not backups:
        return None
    if target in ("", "latest", "-1"):
        return backups[-1]
    if target.isdigit():
        index = int(target)
        newest_first = list(reversed(backups))
        return newest_first[index - 1] if 1 <= index <= len(newest_first) else None
    for path in reversed(backups):
        if path.name == target or path.name.startswith(target) or target in path.name:
            return path
    return None


def restore_backup(paths: Paths, backup: Path, prune: bool) -> bool:
    """Extract a backup over the ssh dir; optionally delete files it lacks."""
    print(f"{CYAN}⏪ Restoring {backup.name} into {paths.ssh_dir}...{RESET}")
    with tempfile.TemporaryDirectory(prefix="ssh_restore_") as stage:
        stage_dir = Path(stage) / "restore"
        stage_dir.mkdir()
        result = subprocess.run(["tar", "-xzf", str(backup), "-C", str(stage_dir)],
                                capture_output=True, text=True)
        if result.returncode != 0:
            print(f"{RED}❌ Could not unpack {backup.name}: {result.stderr.strip()}{RESET}")
            return False
        restore_cloud_to_local(stage_dir, paths.ssh_dir, prune=prune)
    return True


def write_journal(paths: Paths, entry: Dict[str, Any]) -> None:
    _ensure_state(paths.state_dir)
    entry = dict(entry, started=_stamp())
    journal = paths.state_dir / "journal.json"
    journal.write_text(json.dumps(entry, indent=2), encoding="utf-8")
    try:
        journal.chmod(0o600)
    except Exception:
        pass


def clear_journal(paths: Paths) -> None:
    journal = paths.state_dir / "journal.json"
    if journal.exists():
        journal.unlink()


def read_journal(paths: Paths) -> Optional[Dict[str, Any]]:
    journal = paths.state_dir / "journal.json"
    if not journal.exists():
        return None
    try:
        return json.loads(journal.read_text(encoding="utf-8"))
    except Exception:
        return {}


# ==============================================================================
# REMOTE (P2P) HELPERS
# ==============================================================================


def resolve_ssh_host(paths: Paths, target: str) -> str:
    """Resolve a peer name to an SSH route via mesh_core.py when available."""
    if paths.sandbox:
        return target
    mesh_script = Path.home() / ".config" / "scripts" / "mesh_core.py"
    if not mesh_script.exists():
        return target
    try:
        result = subprocess.run(
            [sys.executable, str(mesh_script), "resolve", target],
            capture_output=True,
            text=True,
            timeout=5,
        )
        if result.returncode == 0:
            route = json.loads(result.stdout).get("route")
            if route:
                return route
    except Exception:
        pass
    return target


def extract_remote_target(paths: Paths, host: str, target_dir: Path) -> bool:
    """Extract ~/.ssh from a live remote host over SSH into target_dir."""
    resolved = resolve_ssh_host(paths, host)
    shown = f"{host} via {resolved}" if resolved != host else host
    print(f"Fetching ~/.ssh from {shown}...")

    remote_cmd = 'tar -cz -C "$HOME/.ssh" --exclude "known_hosts*" .'
    ssh_cmd = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=7", resolved, remote_cmd]
    try:
        producer = subprocess.Popen(ssh_cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        consumer = subprocess.Popen(
            ["tar", "-xz", "-C", str(target_dir)],
            stdin=producer.stdout,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        producer.stdout.close()
        _, tar_err = consumer.communicate()
        _, ssh_err = producer.communicate()

        if producer.returncode != 0:
            print(f"{RED}❌ Failed to connect to host '{host}': {ssh_err.decode().strip()}{RESET}")
            return False
        if consumer.returncode != 0:
            print(f"{RED}❌ Failed to unpack files from '{host}': {tar_err.decode().strip()}{RESET}")
            return False
        return True
    except Exception as exc:
        print(f"{RED}❌ Error running SSH command: {exc}{RESET}")
        return False


# ==============================================================================
# ENCRYPTION (age: scrypt + ChaCha20-Poly1305, passphrase mode)
# ==============================================================================


def decrypt_payload(ciphertext_bytes: bytes, target_dir: Path) -> bool:
    """Decrypt an age passphrase payload and extract the tar inside it."""
    with tempfile.TemporaryDirectory(prefix="sm_decrypt_") as stage:
        enc_path = Path(stage) / "payload.age"
        tar_path = Path(stage) / "payload.tar"
        enc_path.write_bytes(ciphertext_bytes)

        result = subprocess.run(["age", "-d", "-o", str(tar_path), str(enc_path)])
        if result.returncode != 0 or not tar_path.exists():
            print(
                f"{RED}❌ Decryption failed: wrong passphrase or tampered payload.{RESET}",
                file=sys.stderr,
            )
            return False

        gzipped = tar_path.read_bytes()[:2] == b"\x1f\x8b"
        unsafe = validate_tar_members(tar_path, gzipped=gzipped)
        if unsafe:
            print(f"{RED}❌ Refusing to extract unsafe path: {unsafe}{RESET}", file=sys.stderr)
            return False

        cmd = ["tar", "-xzf" if gzipped else "-xf", str(tar_path), "-C", str(target_dir)]
        result = subprocess.run(cmd, capture_output=True, text=True)
        if result.returncode != 0:
            print(f"{RED}❌ Failed to unpack payload: {result.stderr.strip()}{RESET}",
                  file=sys.stderr)
            return False

        # Normalize nested 'ssh' or '.ssh' directories from older payloads.
        for sub in ("ssh", ".ssh"):
            nested = target_dir / sub
            if nested.is_dir():
                for item in nested.iterdir():
                    dest = target_dir / item.name
                    if dest.exists():
                        shutil.rmtree(dest) if dest.is_dir() else dest.unlink()
                    shutil.move(str(item), str(target_dir))
                nested.rmdir()
        return True


def build_payload(ssh_dir: Path, out_path: Path) -> bool:
    """tar the ssh dir and encrypt it with age -p (prompts on the terminal)."""
    tar_cmd = ["tar", "--warning=no-file-changed", "--exclude=.git",
               "--exclude=known_hosts*", "-czf", "-", "-C", str(ssh_dir), "."]
    try:
        producer = subprocess.Popen(tar_cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        consumer = subprocess.Popen(["age", "-p", "-o", str(out_path)], stdin=producer.stdout)
        producer.stdout.close()
        age_rc = consumer.wait()
        _, tar_err = producer.communicate()
    except Exception as exc:
        print(f"{RED}❌ Encryption failed: {exc}{RESET}", file=sys.stderr)
        return False

    if age_rc != 0 or producer.returncode != 0:
        print(f"{RED}❌ Encryption failed: {tar_err.decode().strip()}{RESET}", file=sys.stderr)
        if out_path.exists():
            out_path.unlink()
        return False
    return True


def fetch_meta(vault_url: str) -> Optional[Dict[str, Any]]:
    """Return the remote snapshot metadata (rev, device, time, size)."""
    request = urllib.request.Request(
        f"{vault_url.rstrip('/')}/api/meta",
        headers={"User-Agent": "cf-ssh-sync/client"},
    )
    try:
        with urllib.request.urlopen(request, timeout=10) as response:
            return json.loads(response.read().decode("utf-8"))
    except Exception:
        return None


def load_state(paths: Paths) -> Dict[str, Any]:
    state_file = paths.state_dir / "state.json"
    if not state_file.is_file():
        return {}
    try:
        return json.loads(state_file.read_text(encoding="utf-8"))
    except Exception:
        return {}


def save_state(paths: Paths, rev: Optional[int], vault_url: str) -> None:
    if rev is None:
        return
    _ensure_state(paths.state_dir)
    payload = {
        "vault": vault_url,
        "rev": rev,
        "device": get_current_host_name(paths.name_file),
        "updated": _stamp(),
    }
    state_file = paths.state_dir / "state.json"
    state_file.write_text(json.dumps(payload, indent=2), encoding="utf-8")
    try:
        state_file.chmod(0o600)
    except Exception:
        pass


def fetch_cloud_payload(vault_url: str, version: Optional[int]) -> Optional[Tuple[bytes, Optional[int]]]:
    url = f"{vault_url.rstrip('/')}/data"
    if version is not None and version > 0:
        url += f"?v={version}"
    print(f"{CYAN}🌐 Fetching cloud ({'v' + str(version) if version else 'latest'}) from {url}...{RESET}")
    request = urllib.request.Request(url, headers={"User-Agent": "cf-ssh-sync/client"})
    try:
        with urllib.request.urlopen(request, timeout=15) as response:
            rev_header = response.headers.get("X-Vault-Rev", "")
            rev = int(rev_header) if rev_header.isdigit() else None
            return response.read(), rev
    except urllib.error.HTTPError as exc:
        label = f"version {version}" if version else "latest"
        if exc.code == 404:
            print(f"{RED}❌ No snapshot found on cloud for {label}.{RESET}")
        else:
            print(f"{RED}❌ HTTP Error {exc.code}: {exc.reason}{RESET}")
    except Exception as exc:
        print(f"{RED}❌ Network connection failed: {exc}{RESET}")
    return None


def extract_cloud_target(
    paths: Paths, vault_url: str, version: Optional[int], target_dir: Path
) -> bool:
    fetched = fetch_cloud_payload(vault_url, version)
    if fetched is None:
        return False
    payload, rev = fetched
    if not decrypt_payload(payload, target_dir):
        return False
    if version is None:
        save_state(paths, rev, vault_url)
    return True


def upload_local_to_cloud(
    paths: Paths, vault_url: str, sync_token: Optional[str], force: bool = False
) -> int:
    """Encrypt the ssh dir with age and upload it. Returns 0/1/3 (3 = conflict)."""
    ssh_dir = paths.ssh_dir
    if not ssh_dir.is_dir():
        print(f"{RED}❌ Local directory {ssh_dir} does not exist.{RESET}", file=sys.stderr)
        return 1

    meta = fetch_meta(vault_url)
    state = load_state(paths)
    known_rev = state.get("rev")
    remote_rev = meta.get("rev") if meta else None

    if not force and known_rev is not None and remote_rev is not None and known_rev != remote_rev:
        print(f"\n{RED}{BOLD}❌ Conflict: the cloud vault moved ahead of this device.{RESET}")
        print(f"   this device last saw rev {known_rev}, remote is rev {remote_rev}")
        if meta:
            print(f"   last writer : {meta.get('device', '?')} at {meta.get('updated', '?')}")
        print(f"\n   {CYAN}sm pull{RESET}   merge the remote snapshot first")
        print(f"   {CYAN}sm push --force{RESET}   overwrite the remote snapshot\n")
        return 3

    require_tty("push")
    token = sync_token
    if not token:
        try:
            token = getpass.getpass(f"{YELLOW}🔑 Enter SYNC_TOKEN (press Enter if not required): {RESET}").strip()
        except (KeyboardInterrupt, EOFError):
            print("\nAborted.")
            return 1

    print(f"\n{BOLD}{CYAN}🚀 Archiving {ssh_dir} and encrypting with age...{RESET}")
    with tempfile.TemporaryDirectory(prefix="ssh_upload_") as stage:
        enc_path = Path(stage) / "payload.age"
        if not build_payload(ssh_dir, enc_path):
            return 1

        headers = {
            "Content-Type": "application/octet-stream",
            "User-Agent": "cf-ssh-sync/client",
            "X-Device": get_current_host_name(paths.name_file),
        }
        if token:
            headers["X-Sync-Token"] = token
        if known_rev is not None and not force:
            headers["If-Match"] = str(known_rev)

        print(f"{CYAN}🌐 Uploading encrypted payload to {vault_url}...{RESET}")
        request = urllib.request.Request(
            f"{vault_url.rstrip('/')}/data", data=enc_path.read_bytes(),
            headers=headers, method="POST",
        )
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                rev = response.headers.get("X-Vault-Rev")
                save_state(paths, int(rev) if rev and rev.isdigit() else None, vault_url)
                print(f"{GREEN}✔ Pushed to Cloud Vault (rev {rev or '?'}).{RESET}\n")
                return 0
        except urllib.error.HTTPError as exc:
            if exc.code == 401:
                print(f"{RED}❌ Unauthorized (401): Invalid or missing SYNC_TOKEN.{RESET}")
            elif exc.code == 409:
                print(f"{RED}❌ Conflict (409): another device pushed in the meantime. "
                      f"Run 'sm pull' or 'sm push --force'.{RESET}")
            else:
                print(f"{RED}❌ HTTP Error {exc.code}: {exc.reason}{RESET}")
            return 1
        except Exception as exc:
            print(f"{RED}❌ Upload error: {exc}{RESET}")
            return 1


def restore_cloud_to_local(cloud_dir: Path, ssh_dir: Path, prune: bool = False) -> None:
    """Merge an extracted vault snapshot into the local ssh dir.

    With prune=True, files that do not exist in the snapshot are deleted.
    """
    print(f"\n{BOLD}{CYAN}📥 Restoring vault into {ssh_dir}...{RESET}")
    ssh_dir.mkdir(parents=True, exist_ok=True)
    for item in cloud_dir.iterdir():
        if should_ignore(item.name):
            continue
        dest = ssh_dir / item.name
        if item.is_dir():
            shutil.copytree(str(item), str(dest), dirs_exist_ok=True)
        else:
            shutil.copy2(str(item), str(dest))

    if prune:
        source_files = set(get_dir_file_hashes(cloud_dir))
        removed = 0
        for rel in get_dir_file_hashes(ssh_dir):
            if rel not in source_files:
                try:
                    (ssh_dir / rel).unlink()
                    removed += 1
                except Exception:
                    pass
        for root, _, _ in os.walk(ssh_dir, topdown=False):
            path = Path(root)
            if path != ssh_dir and not any(path.iterdir()):
                try:
                    path.rmdir()
                except Exception:
                    pass
        if removed:
            print(f"{MAGENTA}🧹 Removed {removed} file(s) that were not in the snapshot.{RESET}")

    apply_permissions(ssh_dir)
    print(f"{GREEN}✔ Restored vault files into {ssh_dir} with strict permissions (700/600).{RESET}\n")


def fetch_history(vault_url: str) -> List[dict]:
    request = urllib.request.Request(
        f"{vault_url.rstrip('/')}/api/history",
        headers={"User-Agent": "cf-ssh-sync/client"},
    )
    try:
        with urllib.request.urlopen(request, timeout=10) as response:
            return json.loads(response.read().decode("utf-8"))
    except Exception as exc:
        print(f"{RED}❌ Failed to fetch cloud history: {exc}{RESET}", file=sys.stderr)
        return []


def purge_history(vault_url: str, sync_token: Optional[str]) -> bool:
    """Delete every historical snapshot (they stay openable with the old passphrase)."""
    token = sync_token
    if not token:
        try:
            token = getpass.getpass(f"{YELLOW}🔑 Enter SYNC_TOKEN: {RESET}").strip()
        except (KeyboardInterrupt, EOFError):
            print("\nAborted.")
            return False

    headers = {"User-Agent": "cf-ssh-sync/client"}
    if token:
        headers["X-Sync-Token"] = token
    request = urllib.request.Request(
        f"{vault_url.rstrip('/')}/api/history", headers=headers, method="DELETE"
    )
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            if response.status in (200, 204):
                print(f"{GREEN}✔ Old snapshots deleted.{RESET}")
                return True
            print(f"{RED}❌ Purge returned HTTP {response.status}{RESET}")
            return False
    except urllib.error.HTTPError as exc:
        if exc.code == 401:
            print(f"{RED}❌ Unauthorized (401): invalid or missing SYNC_TOKEN.{RESET}")
        elif exc.code in (404, 405):
            print(f"{YELLOW}○ This worker does not support purging history; nothing deleted.{RESET}")
        else:
            print(f"{RED}❌ HTTP Error {exc.code}: {exc.reason}{RESET}")
    except Exception as exc:
        print(f"{RED}❌ Purge failed: {exc}{RESET}")
    return False


# ==============================================================================
# COMPARISON
# ==============================================================================


def compare_directories(
    left_name: str,
    left_dir: Path,
    right_name: str,
    right_dir: Path,
    interactive_diff: bool = False,
) -> Tuple[bool, Dict[str, List[str]]]:
    left_files = get_dir_file_hashes(left_dir)
    right_files = get_dir_file_hashes(right_dir)

    all_keys = sorted(set(left_files).union(right_files))
    synced: List[str] = []
    modified: List[str] = []
    only_left: List[str] = []
    only_right: List[str] = []

    for key in all_keys:
        in_left = key in left_files
        in_right = key in right_files
        if in_left and in_right:
            (synced if left_files[key] == right_files[key] else modified).append(key)
        elif in_left:
            only_left.append(key)
        else:
            only_right.append(key)

    summary = {
        "synced": synced,
        "modified": modified,
        "only_left": only_left,
        "only_right": only_right,
    }

    if not modified and not only_left and not only_right:
        print(f"{GREEN}✔ No differences ({len(synced)} files identical){RESET}\n")
        return True, summary

    parts = [f"{len(synced)} unchanged"]
    if modified:
        parts.append(f"{len(modified)} changed")
    if only_left:
        parts.append(f"{len(only_left)} only on {left_name}")
    if only_right:
        parts.append(f"{len(only_right)} only on {right_name}")
    print(f"\n{' · '.join(parts)}")

    for name in modified:
        print(f"  {YELLOW}M{RESET} {name}")
    for name in only_left:
        print(f"  {MAGENTA}+{RESET} {name}  {DIM}(only on {left_name}){RESET}")
    for name in only_right:
        print(f"  {CYAN}-{RESET} {name}  {DIM}(only on {right_name}){RESET}")
    print("")

    if interactive_diff:
        show_diff_details(left_name, left_dir, right_name, right_dir, summary)

    return False, summary


def page_output(text: str) -> None:
    """Show text through less when interactive, otherwise print it plain."""
    pager = shutil.which("less")
    if sys.stdout.isatty() and pager:
        subprocess.run([pager, "-R", "-F", "-X"], input=text, text=True)
    else:
        sys.stdout.write(text)


def show_diff_text(
    left_name: str,
    left_dir: Path,
    right_name: str,
    right_dir: Path,
    diff_summary: Dict[str, List[str]],
) -> None:
    """Plain-text unified diff — fallback when no diff editor is available."""
    modified = diff_summary.get("modified", [])
    only_left = diff_summary.get("only_left", [])
    only_right = diff_summary.get("only_right", [])

    if not modified and not only_left and not only_right:
        print(f"{GREEN}✔ No differences to display.{RESET}")
        return

    lines: List[str] = []
    for name in modified:
        lines.append(f"\n{BOLD}{name}{RESET}")
        result = subprocess.run(
            ["git", "diff", "--no-index", "--color=always",
             str(left_dir / name), str(right_dir / name)],
            capture_output=True, text=True,
        )
        lines.append(result.stdout)
    if only_left:
        lines.append(f"\n{MAGENTA}Only on {left_name}:{RESET}")
        for name in only_left:
            path = left_dir / name
            lines.append(f"  + {name}  {DIM}({path.stat().st_size if path.exists() else 0:,} bytes){RESET}")
    if only_right:
        lines.append(f"\n{CYAN}Only on {right_name}:{RESET}")
        for name in only_right:
            path = right_dir / name
            lines.append(f"  - {name}  {DIM}({path.stat().st_size if path.exists() else 0:,} bytes){RESET}")
    page_output("".join(lines) + "\n")


VSCODE_FAMILY = ("code", "cursor", "agy")


def _editor_argv(raw: str) -> Optional[Tuple[str, List[str]]]:
    """Turn an editor command into (label, argv) with side-by-side diff flags."""
    import shlex

    try:
        parts = shlex.split(raw)
    except ValueError:
        return None
    if not parts or shutil.which(parts[0]) is None:
        return None
    binary = Path(parts[0]).name
    if binary.lower().endswith((".cmd", ".exe")):
        binary = binary.rsplit(".", 1)[0]
    if binary in VSCODE_FAMILY:
        label = {"code": "VS Code", "cursor": "Cursor", "agy": "Antigravity"}.get(binary, binary)
        for flag in ("--wait", "--diff"):
            if flag not in parts:
                parts.append(flag)
    elif binary in ("nvim", "vim"):
        label = binary
        if "-d" not in parts and "--diff" not in parts:
            parts.append("-d")
    else:
        label = binary
    return label, parts


def _diff_editor_command() -> Optional[Tuple[str, List[str]]]:
    """Pick the side-by-side diff editor: VS Code first, then nvim/vim.

    SM_DIFF_EDITOR overrides the choice (e.g. ``SM_DIFF_EDITOR=nvim``).
    Returns (label, argv prefix), or None when no editor is available.
    """
    override = os.environ.get("SM_DIFF_EDITOR", "").strip()
    if override:
        picked = _editor_argv(override)
        if picked:
            return picked
        print(f"{YELLOW}⚠️  SM_DIFF_EDITOR={override!r} not found; auto-detecting instead.{RESET}")
    for binary in ("code", "nvim", "vim"):
        picked = _editor_argv(binary)
        if picked:
            return picked
    return None


def _open_side_by_side(
    label: str,
    cmd: List[str],
    name: str,
    left_path: Optional[Path],
    right_path: Optional[Path],
) -> bool:
    """Open one file pair side-by-side; a missing side opens as an empty file."""
    with tempfile.TemporaryDirectory(prefix="sm_diff_") as stage:
        def _side(path: Optional[Path], side: str) -> Path:
            if path is not None and path.exists():
                return path
            empty = Path(stage) / side / name
            empty.parent.mkdir(parents=True, exist_ok=True)
            empty.write_bytes(b"")
            return empty

        left = _side(left_path, "left")
        right = _side(right_path, "right")
        print(f"{DIM}Opening {name} in {label}: "
              f"{left_path if left_path is not None else '(missing)'}{RESET} ↔ "
              f"{right_path if right_path is not None else '(missing)'}{RESET}")
        try:
            result = subprocess.run([*cmd, str(left), str(right)])
        except OSError as exc:
            print(f"{RED}❌ Could not launch {label}: {exc}{RESET}")
            return False
        return result.returncode == 0


def show_diff_details(
    left_name: str,
    left_dir: Path,
    right_name: str,
    right_dir: Path,
    diff_summary: Dict[str, List[str]],
) -> None:
    """Show differences side-by-side (like cdiff): VS Code first, else nvim.

    Falls back to the plain-text diff when no editor is available or stdin
    is not a tty. A file that exists on only one side is diffed against an
    empty placeholder so its full content is still visible.
    """
    modified = diff_summary.get("modified", [])
    only_left = diff_summary.get("only_left", [])
    only_right = diff_summary.get("only_right", [])

    if not modified and not only_left and not only_right:
        print(f"{GREEN}✔ No differences to display.{RESET}")
        return

    picked = _diff_editor_command()
    if picked is None or not sys.stdin.isatty():
        show_diff_text(left_name, left_dir, right_name, right_dir, diff_summary)
        return
    label, cmd = picked

    entries: List[Tuple[str, Optional[Path], Optional[Path], str]] = []
    for name in modified:
        entries.append((name, left_dir / name, right_dir / name, "changed"))
    for name in only_left:
        entries.append((name, left_dir / name, None, f"only on {left_name}"))
    for name in only_right:
        entries.append((name, None, right_dir / name, f"only on {right_name}"))

    print(f"\n{BOLD}Side-by-side diff ({label}): left = {left_name} · right = {right_name}{RESET}")
    print(f"{DIM}A side where the file is missing opens empty. The local side is the "
          f"real file; the peer/cloud side is a temp snapshot.{RESET}")
    for index, (name, _left, _right, status) in enumerate(entries, start=1):
        print(f"  {CYAN}[{index}]{RESET} {name}  {DIM}({status}){RESET}")

    while True:
        try:
            choice = input(
                f"{BOLD}Open diff [1-{len(entries)}/a=all/q=back]: {RESET}"
            ).strip().lower()
        except (KeyboardInterrupt, EOFError):
            print("")
            return
        if choice in ("", "q", "quit", "back"):
            return
        if choice in ("a", "all"):
            selected = entries
        elif choice.isdigit() and 1 <= int(choice) <= len(entries):
            selected = [entries[int(choice) - 1]]
        else:
            print(f"{YELLOW}Please enter a number (1-{len(entries)}), 'a' for all, or 'q'.{RESET}")
            continue
        for name, left_path, right_path, _status in selected:
            if not _open_side_by_side(label, cmd, name, left_path, right_path):
                print(f"{YELLOW}⚠️  {label} failed; showing the text diff instead.{RESET}")
                show_diff_text(left_name, left_dir, right_name, right_dir, diff_summary)
                return


# ==============================================================================
# SUBCOMMANDS
# ==============================================================================


def cmd_push(args: argparse.Namespace, paths: Paths) -> int:
    vault_url, sync_token, explicit_url = load_vault_config(paths)
    if paths.sandbox and not explicit_url:
        print(
            f"{RED}❌ sandbox mode: uploading to the cloud vault is blocked.{RESET}\n"
            f"{DIM}For testing, set SM_VAULT_URL explicitly to a local worker (wrangler dev).{RESET}",
            file=sys.stderr,
        )
        return 2

    require_deps(*DEPS_CLOUD)
    print(f"{BOLD}{MAGENTA}== Push SSH & Secrets to Cloud Vault ({vault_url}) =={RESET}")
    return upload_local_to_cloud(paths, vault_url, sync_token, force=getattr(args, "force", False))


def cmd_rekey(args: argparse.Namespace, paths: Paths) -> int:
    """Re-encrypt ~/.ssh with a new passphrase (passphrase mode = no key material)."""
    vault_url, sync_token, explicit_url = load_vault_config(paths)
    if paths.sandbox and not explicit_url:
        print(
            f"{RED}❌ sandbox mode: uploading to the cloud vault is blocked.{RESET}\n"
            f"{DIM}For testing, set SM_VAULT_URL explicitly to a local worker (wrangler dev).{RESET}",
            file=sys.stderr,
        )
        return 2

    require_deps(*DEPS_CLOUD)
    print(f"{BOLD}{MAGENTA}== Rekey the Cloud Vault ({vault_url}) =={RESET}")
    print(
        f"{DIM}Local ~/.ssh is re-encrypted with a new passphrase and uploaded.\n"
        f"Every other device needs the new passphrase on its next pull.\n"
        f"Older snapshots stay openable with the OLD passphrase until deleted.{RESET}\n"
    )

    meta = fetch_meta(vault_url)
    known_rev = load_state(paths).get("rev")
    remote_rev = meta.get("rev") if meta else None
    if not args.force and known_rev is not None and remote_rev is not None and known_rev != remote_rev:
        print(f"{RED}{BOLD}❌ Conflict: the cloud vault moved ahead of this device.{RESET}")
        print(f"   this device last saw rev {known_rev}, remote is rev {remote_rev}")
        print(f"   {CYAN}sm pull{RESET} first, or {CYAN}sm rekey --force{RESET}\n")
        return 3

    require_tty("rekey")
    print(f"{YELLOW}Type the NEW passphrase twice when age asks (do not leave it empty).{RESET}")
    rc = upload_local_to_cloud(paths, vault_url, sync_token, force=args.force)
    if rc != 0:
        return rc

    if args.keep_history:
        print(f"{YELLOW}○ Old snapshots kept — they still open with the old passphrase.{RESET}\n")
        return 0

    history = fetch_history(vault_url)
    if not history:
        return 0

    if not args.purge:
        try:
            answer = input(
                f"{YELLOW}⚠️  Delete {len(history)} old snapshot(s) now? "
                f"They were encrypted with the old passphrase. [y/N]: {RESET}"
            ).strip().lower()
        except (KeyboardInterrupt, EOFError):
            print("\nCancelled.")
            return 130
        if answer not in ("y", "yes"):
            print(f"{DIM}Kept. Delete later with: sm purge{RESET}\n")
            return 0

    purge_history(vault_url, sync_token)
    return 0


def cmd_pull(args: argparse.Namespace, paths: Paths) -> int:
    vault_url, _, _ = load_vault_config(paths)
    require_deps(*DEPS_CLOUD)
    require_tty("pull")

    host = get_current_host_name(paths.name_file)
    label = f"v{args.version}" if args.version else "latest"
    print(f"{BOLD}{CYAN}== Pull SSH & Secrets from Cloud Vault ({label}) =={RESET}")

    with tempfile.TemporaryDirectory(prefix="ssh_pull_") as stage:
        stage_dir = Path(stage) / "vault"
        stage_dir.mkdir(parents=True, exist_ok=True)
        if not extract_cloud_target(paths, vault_url, args.version, stage_dir):
            return 1

        identical, _ = compare_directories(
            f"local ({host})", paths.ssh_dir, f"cloud ({label})", stage_dir,
            interactive_diff=args.diff,
        )
        if identical:
            print(f"{GREEN}✔ Local {paths.ssh_dir} is already up to date with cloud ({label}).{RESET}")
            return 0
        if args.dry_run:
            print(f"\n{YELLOW}Dry-run mode: skipped applying changes.{RESET}")
            return 0
        if not args.yes:
            extra = " (extra local files will be deleted)" if args.prune else ""
            try:
                answer = input(
                    f"\n{YELLOW}⚠️  Apply changes from cloud ({label}) to {paths.ssh_dir}{extra}? [y/N]: {RESET}"
                ).strip().lower()
            except (KeyboardInterrupt, EOFError):
                print("\nCancelled.")
                return 130
            if answer not in ("y", "yes"):
                print("Aborted.")
                return 0

        create_backup(paths, "pre-pull")
        write_journal(paths, {"op": "pull", "version": args.version, "prune": args.prune})
        try:
            restore_cloud_to_local(stage_dir, paths.ssh_dir, prune=args.prune)
        finally:
            clear_journal(paths)
        return 0


def sync_peer_p2p(
    peer: str,
    paths: Paths,
    dry_run: bool = False,
    interactive_diff: bool = False,
    mirror_mode: bool = False,
    allow_remote: bool = False,
) -> bool:
    host = get_current_host_name(paths.name_file)

    if paths.sandbox and mirror_mode and not allow_remote:
        print(f"{RED}❌ sandbox mode: changing another device is blocked "
              f"(pass --allow-remote to allow).{RESET}")
        return False

    with tempfile.TemporaryDirectory(prefix=f"ssh_sync_{peer}_") as stage:
        remote_stage = Path(stage) / peer
        remote_stage.mkdir(parents=True, exist_ok=True)
        if not extract_remote_target(paths, peer, remote_stage):
            return False

        identical, summary = compare_directories(
            f"local ({host})", paths.ssh_dir, f"peer:{peer}", remote_stage,
            interactive_diff=interactive_diff,
        )
        if identical:
            print(f"{GREEN}✔ Local {paths.ssh_dir} and peer '{peer}' are already identical.{RESET}\n")
            return True
        if dry_run:
            print(f"{YELLOW}Dry-run: changes between local and {peer} displayed above.{RESET}\n")
            return True

        only_remote = summary.get("only_right", [])
        if mirror_mode:
            return execute_peer_push(peer, paths, only_remote, mirror=True)

        modified = summary.get("modified", [])
        only_local = summary.get("only_left", [])
        can_pull = bool(modified or only_remote)
        can_push = bool(modified or only_local)

        def _push_desc() -> str:
            bits = []
            if only_local:
                bits.append(f"adds {len(only_local)} file(s)")
            if modified:
                bits.append(f"overwrites {len(modified)} remote file(s)")
            return ", ".join(bits) if bits else "nothing to push"

        while True:
            print(f"{BOLD}Choose action for {peer}:{RESET}")
            if can_pull:
                if modified:
                    desc = f"overwrites {len(modified)} local file(s)"
                    if only_remote:
                        desc += f", adds {len(only_remote)}"
                else:
                    desc = f"adds {len(only_remote)} file(s)"
                print(f"  {CYAN}[l]{RESET} Pull from {peer}  {DIM}({desc}){RESET}")
            if can_push:
                print(f"  {CYAN}[p]{RESET} Push to {peer}    {DIM}({_push_desc()}){RESET}")
            if only_remote:
                print(f"  {RED}[m]{RESET} Push & mirror {peer}  "
                      f"{RED}(deletes {len(only_remote)} extra file(s) on {peer}){RESET}")
            print(f"  {YELLOW}[d]{RESET} Show diff (side-by-side)")
            print(f"  {DIM}[q]{RESET} Cancel")

            choices = (["l"] if can_pull else []) + (["p"] if can_push else []) \
                + (["m"] if only_remote else []) + ["d", "q"]
            try:
                choice = input(f"{BOLD}Action [{'/'.join(choices)}]: {RESET}").strip().lower()
            except (KeyboardInterrupt, EOFError):
                print("")
                return True

            if choice in ("d", "diff", "details"):
                show_diff_details(f"local ({host})", paths.ssh_dir, f"peer:{peer}", remote_stage, summary)
                continue
            break

        if choice == "l" and can_pull:
            create_backup(paths, f"pre-sync-{peer}")
            write_journal(paths, {"op": "sync-pull", "peer": peer})
            try:
                restore_cloud_to_local(remote_stage, paths.ssh_dir)
            finally:
                clear_journal(paths)
            return True

        if choice in ("p", "m"):
            mirror = choice == "m"
            if mirror and not only_remote:
                return True
            if not mirror and not can_push:
                return True
            if paths.sandbox and not allow_remote:
                print(f"{RED}❌ sandbox mode: writing to '{peer}' is blocked "
                      f"(pass --allow-remote to allow).{RESET}")
                return False
            return execute_peer_push(peer, paths, only_remote, mirror=mirror)

        print("Cancelled.")
        return True


def execute_peer_push(peer: str, paths: Paths, prune_files: List[str], mirror: bool = False) -> bool:
    resolved = resolve_ssh_host(paths, peer)
    label = "Push & Mirror" if mirror else "Push"
    print(f"{CYAN}🚀 Streaming local {paths.ssh_dir} to remote {peer} ({resolved}) [{label}]...{RESET}")

    tar_cmd = ["tar", "-cz", "--exclude=known_hosts*", "-C", str(paths.ssh_dir), "."]
    ssh_cmd = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", resolved,
               'tar -xz -C "$HOME/.ssh"']
    try:
        producer = subprocess.Popen(tar_cmd, stdout=subprocess.PIPE)
        consumer = subprocess.Popen(ssh_cmd, stdin=producer.stdout,
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        producer.stdout.close()
        _, err = consumer.communicate()
        if consumer.returncode != 0:
            print(f"{RED}❌ Push to peer '{peer}' failed: {err.decode().strip()}{RESET}\n")
            return False

        if mirror and prune_files:
            print(f"{MAGENTA}🧹 Pruning {len(prune_files)} extra file(s) on remote '{peer}'...{RESET}")
            quoted = " ".join(shlex_quote(name) for name in prune_files)
            dirs = sorted({str(Path(name).parent) for name in prune_files if "/" in name},
                          key=len, reverse=True)
            rmdirs = " && ".join(f"rmdir -p {shlex_quote(d)} 2>/dev/null || true" for d in dirs)
            prune_cmd = f'cd "$HOME/.ssh" && rm -f {quoted}'
            if rmdirs:
                prune_cmd += f" && {rmdirs}"
            result = subprocess.run(
                ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", resolved, prune_cmd],
                capture_output=True, text=True,
            )
            if result.returncode == 0:
                print(f"{GREEN}✔ Extra files deleted on '{peer}'.{RESET}")
            else:
                print(f"{YELLOW}⚠️  Notice during file deletion on '{peer}': {result.stderr.strip()}{RESET}")

        print(f"{GREEN}✔ Successfully synced local {paths.ssh_dir} to peer '{peer}'!{RESET}\n")
        return True
    except Exception as exc:
        print(f"{RED}❌ Sync push error: {exc}{RESET}\n")
        return False


def shlex_quote(value: str) -> str:
    import shlex

    return shlex.quote(value)


def cmd_sync(args: argparse.Namespace, paths: Paths) -> int:
    devices = load_devices(paths)
    host = get_current_host_name(paths.name_file)

    if args.peer:
        key = args.peer.lower()
        targets = {key: devices.get(key, {"name": args.peer})}
    else:
        targets = {
            name: cfg for name, cfg in devices.items()
            if isinstance(cfg, dict) and cfg.get("sync") is True and name.lower() != host.lower()
        }

    if not targets:
        print(f"{YELLOW}No syncable peer devices found in devices.toml.{RESET}")
        return 0

    print(f"{BOLD}sm sync · {host} → {', '.join(targets)}{RESET}\n")

    ok = True
    for peer in targets:
        if not sync_peer_p2p(
            peer, paths,
            dry_run=args.dry_run,
            interactive_diff=args.diff,
            mirror_mode=args.mirror,
            allow_remote=getattr(args, "allow_remote", False),
        ):
            ok = False
    return 0 if ok else 1


def cmd_status(args: argparse.Namespace, paths: Paths) -> int:
    vault_url, _, _ = load_vault_config(paths)
    require_deps(*DEPS_CLOUD)
    require_tty("status")
    host = get_current_host_name(paths.name_file)

    print(f"{BOLD}🔍 Inspecting local status against Cloud Vault ({vault_url})...{RESET}")
    with tempfile.TemporaryDirectory(prefix="ssh_status_") as stage:
        stage_dir = Path(stage) / "cloud"
        stage_dir.mkdir(parents=True, exist_ok=True)
        if not extract_cloud_target(paths, vault_url, None, stage_dir):
            return 1

        local_files = get_dir_file_hashes(paths.ssh_dir)
        cloud_files = get_dir_file_hashes(stage_dir)
        keys = sorted(set(local_files).union(cloud_files))
        modified = [k for k in keys if k in local_files and k in cloud_files and local_files[k] != cloud_files[k]]
        only_local = [k for k in keys if k in local_files and k not in cloud_files]
        only_cloud = [k for k in keys if k in cloud_files and k not in local_files]

        if not modified and not only_local and not only_cloud:
            print(f"{GREEN}✔ Local {paths.ssh_dir} is clean and in sync with Cloud Vault.{RESET}")
            return 0

        print(f"\n{BOLD}Status breakdown:{RESET}")
        for name in modified:
            print(f"  {YELLOW}M  {name}{RESET}")
        for name in only_local:
            print(f"  {MAGENTA}+  {name} (local only - run 'sm push' to upload){RESET}")
        for name in only_cloud:
            print(f"  {CYAN}-  {name} (cloud only - run 'sm pull' to download){RESET}")
        return 0


def cmd_history(args: argparse.Namespace, paths: Paths) -> int:
    vault_url, _, _ = load_vault_config(paths)
    print(f"{BOLD}📦 Cloud Vault History ({vault_url}){RESET}")
    history = fetch_history(vault_url)
    if not history:
        print(f"{YELLOW}No snapshot history available or failed to reach worker.{RESET}")
        return 1

    print(f"\n{'VER':<8} {'TIMESTAMP (UTC)':<28} {'SIZE':<12}")
    print("-" * 50)
    for entry in history:
        label = "Latest" if entry.get("version") == 0 else f"v{entry.get('version')}"
        print(f"{BOLD}{label:<8}{RESET} {entry.get('timestamp', '-'):<28} {entry.get('size', 0):,} bytes")
    print("\n💡 Tip: Pull any snapshot using: sm pull -v <num>")
    return 0


def cmd_purge(args: argparse.Namespace, paths: Paths) -> int:
    """Delete all historical snapshots (they stay openable with old passphrases)."""
    vault_url, sync_token, explicit_url = load_vault_config(paths)
    if paths.sandbox and not explicit_url:
        print(f"{RED}❌ sandbox mode: cloud vault operations are blocked.{RESET}", file=sys.stderr)
        return 2

    history = fetch_history(vault_url)
    if not history:
        print(f"{GREEN}✔ No snapshots to delete.{RESET}")
        return 0

    print(f"{BOLD}🗑  Snapshot history on {vault_url}{RESET}\n")
    for entry in history:
        print(f"  v{entry.get('version', '?')}  rev {entry.get('rev', '?')}  "
              f"{entry.get('timestamp', '?')}  {entry.get('size', 0):,} bytes")
    print(f"\n{YELLOW}These snapshots are still decryptable with older passphrases.{RESET}")

    if not args.yes:
        try:
            answer = input(f"{YELLOW}⚠️  Delete all of them? [y/N]: {RESET}").strip().lower()
        except (KeyboardInterrupt, EOFError):
            print("\nCancelled.")
            return 130
        if answer not in ("y", "yes"):
            print("Aborted.")
            return 0

    return 0 if purge_history(vault_url, sync_token) else 1


def cmd_backup(args: argparse.Namespace, paths: Paths) -> int:
    backups = list_backups(paths.state_dir)
    if not backups:
        print(f"{YELLOW}No local backups yet ({paths.state_dir / 'backups'}).{RESET}")
        print(f"{DIM}One is created automatically before every pull/sync-pull.{RESET}")
        return 0

    print(f"{BOLD}🗂  Local backups ({paths.state_dir / 'backups'}){RESET}\n")
    print(f"{'#':<4} {'NAME':<32} {'SIZE':>10}  WHEN (UTC)")
    print("-" * 75)
    for index, path in enumerate(reversed(backups), start=1):
        stat = path.stat()
        when = datetime.datetime.fromtimestamp(stat.st_mtime, datetime.timezone.utc)
        print(f"{index:<4} {path.name:<32} {stat.st_size:>10,}  {when:%Y-%m-%d %H:%M}")
    print(f"\n{DIM}Restore with: sm restore <name|index>   (or: sm undo){RESET}")
    return 0


def cmd_restore(args: argparse.Namespace, paths: Paths) -> int:
    target = _resolve_backup(paths.state_dir, args.target)
    if target is None:
        print(f"{RED}❌ No matching backup for '{args.target}'.{RESET}")
        print(f"{DIM}List them with: sm backup{RESET}")
        return 1

    prune = not args.keep_extra
    print(f"{BOLD}⏪ Restore {target.name}{RESET}{' (mirror)' if prune else ' (keep extra files)'}")

    if not args.yes:
        try:
            answer = input(f"{YELLOW}⚠️  Restore {target.name} into {paths.ssh_dir}? [y/N]: {RESET}").strip().lower()
        except (KeyboardInterrupt, EOFError):
            print("\nCancelled.")
            return 130
        if answer not in ("y", "yes"):
            print("Aborted.")
            return 0

    create_backup(paths, "pre-restore")
    write_journal(paths, {"op": "restore", "source": target.name, "prune": prune})
    try:
        ok = restore_backup(paths, target, prune=prune)
    finally:
        clear_journal(paths)
    if ok:
        print(f"{GREEN}✔ Restored {target.name}.{RESET}")
    return 0 if ok else 1


def cmd_undo(args: argparse.Namespace, paths: Paths) -> int:
    """Restore the newest backup (the state right before the last write)."""
    target = _resolve_backup(paths.state_dir, "latest")
    if target is None:
        print(f"{RED}❌ Nothing to undo: no local backups found.{RESET}")
        return 1
    print(f"{BOLD}↩️  Undo → {target.name}{RESET}")
    return cmd_restore(
        argparse.Namespace(target=target.name, keep_extra=False, yes=args.yes), paths
    )


def cmd_doctor(args: argparse.Namespace, paths: Paths) -> int:
    print(f"{BOLD}{MAGENTA}== sm doctor =={RESET}\n")
    print(f"  version    : {VERSION}")
    print(f"  sandbox    : {'yes → ' + str(paths.root) if paths.sandbox else 'no'}")
    print(f"  ssh dir    : {paths.ssh_dir}")
    print(f"  state dir  : {paths.state_dir}")
    print(f"  device     : {get_current_host_name(paths.name_file)}")

    print(f"\n{BOLD}Dependencies{RESET}")
    for name in ("tar", "age"):
        found = shutil.which(name)
        if found:
            print(f"  {GREEN}✔{RESET} {name:<8} {DIM}{found}{RESET}")
        else:
            print(f"  {RED}✖{RESET} {name:<8} missing → {BOLD}{install_hint(name)}{RESET}")

    print(f"\n{BOLD}Vault{RESET}")
    vault_url, token, explicit = load_vault_config(paths)
    print(f"  url        : {vault_url}{' (explicit)' if explicit else ' (default)'}")
    print(f"  token      : {'set' if token else 'not set'}")
    meta = fetch_meta(vault_url)
    known_rev = load_state(paths).get("rev")
    if meta is None:
        print(f"  remote     : {RED}unreachable{RESET}")
    elif not meta.get("rev"):
        print(f"  remote     : {GREEN}reachable{RESET} — empty (no snapshot uploaded yet)")
    else:
        remote_rev = meta.get("rev")
        print(f"  remote     : {GREEN}reachable{RESET} — rev {remote_rev}, "
              f"{meta.get('size', 0):,} bytes, {meta.get('device', '?')} at {meta.get('updated', '?')}")
        if known_rev is not None and remote_rev != known_rev:
            print(f"  {YELLOW}!{RESET} vault moved ahead (this device saw rev {known_rev}) → "
                  f"{DIM}sm pull{RESET}")
    print(f"  this device: rev {known_rev if known_rev is not None else 'unknown'}")

    print(f"\n{BOLD}Permissions{RESET}")
    secrets_dir = paths.ssh_dir / "secrets"
    for label, path, expected in (("ssh dir", paths.ssh_dir, 0o700), ("secrets", secrets_dir, 0o700)):
        if not path.exists():
            print(f"  {YELLOW}○{RESET} {label:<10} does not exist")
            continue
        mode = path.stat().st_mode & 0o777
        mark = f"{GREEN}✔{RESET}" if mode == expected else f"{YELLOW}!{RESET}"
        print(f"  {mark} {label:<10} {oct(mode)}")
    if secrets_dir.is_dir():
        bad = []
        for item in secrets_dir.rglob("*"):
            if item.is_file() and item.suffix != ".pub":
                mode = item.stat().st_mode & 0o777
                if mode & 0o077:
                    bad.append(item)
        if bad:
            print(f"  {YELLOW}!{RESET} {len(bad)} file(s) readable by group/others "
                  f"(expected 600) → {DIM}chmod 600 {bad[0]}{RESET}")
        else:
            print(f"  {GREEN}✔{RESET} secret files are 600")

    print(f"\n{BOLD}Safety net{RESET}")
    backups = list_backups(paths.state_dir)
    if backups:
        newest = backups[-1]
        print(f"  {GREEN}✔{RESET} {len(backups)} backup(s), newest {newest.name} "
              f"({newest.stat().st_size:,} bytes)")
    else:
        print(f"  {YELLOW}○{RESET} no local backups yet (created before each pull/sync-pull)")

    journal = read_journal(paths)
    if journal:
        print(f"  {RED}!{RESET} unfinished operation: {journal.get('op', '?')} "
              f"started {journal.get('started', '?')} → {DIM}run 'sm undo' then 'sm doctor' again{RESET}")
    else:
        print(f"  {GREEN}✔{RESET} no unfinished operation")
    print("")
    return 0


# ==============================================================================
# PROJECT SECRET LINKS (vault-side manifests)
# ==============================================================================
#
# Layout: ~/.ssh/secrets/<slug>/.secrets.toml describes symlinks to create
# inside a clone of that project, wherever it lives:
#
#   [[links]]
#   src = "<slug>/.env"        # relative to ~/.ssh/secrets/
#   dst = ".env"               # relative to the project root
#
#   [[links]]
#   src = "<slug>/secrets"
#   dst = "secrets"
#   type = "dir"
#
# Neither src nor dst paths may nest inside each other. Files linked at
# their own project path live at the slug-folder root; everything reached
# through a project `secrets/` entry point lives under <slug>/secrets/.
# Ignore coverage is the project's own business (.gitignore first,
# .stignore additionally for Syncthing projects): sm never edits those
# files, it only warns and asks for a second confirmation.


def vault_secrets_root(paths: Paths) -> Path:
    return paths.ssh_dir / "secrets"


def _valid_slug(slug: str) -> bool:
    return bool(slug) and slug not in (".", "..") and "/" not in slug and "\\" not in slug


def list_manifest_slugs(paths: Paths) -> List[str]:
    root = vault_secrets_root(paths)
    if not root.is_dir():
        return []
    return sorted(
        item.name for item in root.iterdir()
        if item.is_dir() and (item / ".secrets.toml").is_file()
    )


def _clean_rel(value: Any, field: str) -> PurePosixPath:
    if not isinstance(value, str) or not value.strip():
        raise ValueError(f"manifest field '{field}' must be a non-empty string")
    rel = PurePosixPath(value.strip())
    if rel.is_absolute() or ".." in rel.parts or str(rel) == ".":
        raise ValueError(f"manifest field '{field}' must be a relative path inside its root: {value!r}")
    return rel


def _rel_overlap(a: PurePosixPath, b: PurePosixPath) -> bool:
    return a == b or a in b.parents or b in a.parents


def load_manifest_entries(vault_root: Path, slug: str) -> List[Dict[str, str]]:
    manifest = vault_root / slug / ".secrets.toml"
    if not manifest.is_file():
        raise FileNotFoundError(manifest)
    import tomllib

    data = tomllib.loads(manifest.read_text(encoding="utf-8"))
    raw = data.get("links")
    if not isinstance(raw, list) or not raw:
        raise ValueError(f"{manifest} has no [[links]] entries")
    entries: List[Dict[str, str]] = []
    for index, item in enumerate(raw):
        if not isinstance(item, dict):
            raise ValueError(f"manifest entry {index} is not a table")
        src = _clean_rel(item.get("src"), "src")
        dst = _clean_rel(item.get("dst"), "dst")
        kind = item.get("type", "file")
        if kind not in ("file", "dir"):
            raise ValueError(f"manifest entry {index} ({dst}): type must be 'file' or 'dir'")
        entries.append({"src": str(src), "dst": str(dst), "type": kind})
    for field in ("src", "dst"):
        for i, left in enumerate(entries):
            for right in entries[i + 1:]:
                if _rel_overlap(PurePosixPath(left[field]), PurePosixPath(right[field])):
                    raise ValueError(
                        f"manifest {field} paths nest inside each other: "
                        f"'{left[field]}' and '{right[field]}' — keep src/dst siblings, "
                        f"move nested data under the dir entry instead"
                    )
    return entries


# --- ignore coverage (.gitignore primary, .stignore for Syncthing) ----------


def _ignore_pattern_matches(pattern: str, dst: str) -> bool:
    pat = pattern.strip()
    if not pat or pat.startswith("#"):
        return False
    anchored = pat.startswith("/") or "/" in pat.rstrip("/")
    pat = pat.strip("/")
    if not pat:
        return False
    parts = PurePosixPath(dst).parts
    if not anchored and "/" not in pat:
        return any(fnmatch.fnmatchcase(part, pat) for part in parts)
    prefixes = ["/".join(parts[:i]) for i in range(1, len(parts) + 1)]
    return any(fnmatch.fnmatchcase(prefix, pat) for prefix in prefixes)


def _ignore_file_covers(path: Path, dst: str) -> bool:
    if not path.is_file():
        return False
    covered = False
    for raw in path.read_text(encoding="utf-8", errors="ignore").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        negated = line.startswith("!")
        if negated:
            line = line[1:]
        if _ignore_pattern_matches(line, dst):
            covered = not negated
    return covered


def ignore_problems(project_root: Path, dsts: List[str]) -> Tuple[List[str], List[str]]:
    """Return (problems, suggested lines). sm never edits ignore files."""
    problems: List[str] = []
    suggested: List[str] = []

    gitignore = project_root / ".gitignore"
    git_exclude = project_root / ".git" / "info" / "exclude"
    if not gitignore.is_file() and not git_exclude.is_file():
        problems.append("project has no .gitignore - git coverage for links is unknown")
        suggested.extend("/" + dst for dst in dsts)
    else:
        for dst in dsts:
            if not (_ignore_file_covers(gitignore, dst) or _ignore_file_covers(git_exclude, dst)):
                problems.append(f".gitignore does not cover link \"{dst}\"")
                suggested.append("/" + dst)

    stignore = project_root / ".stignore"
    if stignore.is_file():
        for dst in dsts:
            if not _ignore_file_covers(stignore, dst):
                problems.append(f".stignore (Syncthing sync) does not cover link \"{dst}\"")
                suggested.append("/" + dst)

    seen = set()
    unique_suggested = [line for line in suggested if not (line in seen or seen.add(line))]
    return problems, unique_suggested


def print_ignore_problems(problems: List[str], suggested: List[str]) -> None:
    if not problems:
        return
    print(f"\n{YELLOW}⚠ ignore coverage warning:{RESET}")
    for problem in problems:
        print(f"  {YELLOW}•{RESET} {problem}")
    if suggested:
        print(f"  {DIM}Add these lines yourself to .gitignore (and .stignore for Syncthing projects):{RESET}")
        for line in suggested:
            print(f"    {line}")


def confirm_gate(problems: List[str], yes: bool, dry_run: bool) -> Optional[int]:
    """Ask the second confirmation when problems exist. None = proceed."""
    if not problems:
        return None
    if dry_run:
        print(f"\n{DIM}dry-run: would have asked for second confirmation{RESET}")
        return None
    if yes:
        print(f"{DIM}Second confirmation skipped via -y{RESET}")
        return None
    if not sys.stdin.isatty():
        print(f"\n{RED}❌ Second confirmation needs an interactive terminal (or pass -y).{RESET}")
        return 130
    try:
        answer = input(f"{BOLD}Continue? [y/N]: {RESET}").strip().lower()
    except (KeyboardInterrupt, EOFError):
        print("\nAborted.")
        return 130
    if answer not in ("y", "yes"):
        print("Aborted.")
        return 130
    return None


# --- filesystem helpers -------------------------------------------------------


def apply_vault_permissions(path: Path) -> None:
    try:
        if path.is_symlink():
            return
        if path.is_dir():
            for root, dirs, files in os.walk(path):
                Path(root).chmod(0o700)
                for name in dirs:
                    child = Path(root) / name
                    if not child.is_symlink():
                        child.chmod(0o700)
                for name in files:
                    child = Path(root) / name
                    if not child.is_symlink():
                        child.chmod(0o600)
        elif path.exists():
            path.chmod(0o600)
    except OSError as exc:
        print(f"{YELLOW}⚠️  chmod on {path}: {exc}{RESET}")


def create_relative_link(src_abs: Path, dst_abs: Path, is_dir: bool) -> None:
    """(Re)create dst_abs as a relative symlink to src_abs. Caller checked conflicts."""
    dst_abs.parent.mkdir(parents=True, exist_ok=True)
    if os.path.lexists(dst_abs):
        dst_abs.unlink()
    target = os.path.relpath(src_abs, dst_abs.parent)
    try:
        os.symlink(target, dst_abs, target_is_directory=is_dir)
    except (NotImplementedError, TypeError):
        os.symlink(target, dst_abs)


def move_path(src: Path, dst: Path) -> None:
    try:
        os.rename(src, dst)
        return
    except OSError as exc:
        if exc.errno != errno.EXDEV:
            raise
    if src.is_dir() and not src.is_symlink():
        shutil.copytree(src, dst, symlinks=True)
        shutil.rmtree(src)
    else:
        shutil.copy2(src, dst)
        src.unlink()


def _render_manifest_entry(src: str, dst: str, is_dir: bool) -> str:
    lines = ["[[links]]", f"src = {json.dumps(src)}", f"dst = {json.dumps(dst)}"]
    if is_dir:
        lines.append('type = "dir"')
    return "\n".join(lines) + "\n"


def upsert_manifest_entry(vault_root: Path, slug: str, src: str, dst: str, is_dir: bool) -> bool:
    """Append an entry to <slug>/.secrets.toml (created on demand). True if changed."""
    slug_dir = vault_root / slug
    slug_dir.mkdir(parents=True, exist_ok=True)
    try:
        slug_dir.chmod(0o700)
    except OSError:
        pass
    manifest = slug_dir / ".secrets.toml"
    entry = _render_manifest_entry(src, dst, is_dir)
    if manifest.is_file():
        for existing in load_manifest_entries(vault_root, slug):
            if existing["dst"] == dst:
                if existing["src"] == src:
                    return False
                raise ValueError(
                    f"manifest already has src=\"{existing['src']}\" for \"{dst}\"; fix it manually first"
                )
        text = manifest.read_text(encoding="utf-8")
        if text and not text.endswith("\n"):
            text += "\n"
        if text and not text.endswith("\n\n"):
            text += "\n"
        manifest.write_text(text + entry, encoding="utf-8")
    else:
        header = (
            "# sm project-secrets manifest (vault side; synced by sm, never in the project repo)\n"
            "# src = relative to ~/.ssh/secrets/ · dst = relative to the project root\n"
            "# Neither src nor dst may nest inside another entry.\n\n"
        )
        manifest.write_text(header + entry, encoding="utf-8")
    try:
        manifest.chmod(0o600)
    except OSError:
        pass
    return True


def _check_new_entry(entries: List[Dict[str, str]], src: str, dst: str) -> None:
    for existing in entries:
        if existing["dst"] == dst and existing["src"] == src:
            return
        if _rel_overlap(PurePosixPath(dst), PurePosixPath(existing["dst"])):
            raise ValueError(
                f"\"{dst}\" nests inside manifest entry \"{existing['dst']}\""
            )
        if _rel_overlap(PurePosixPath(src), PurePosixPath(existing["src"])):
            raise ValueError(
                f"\"{src}\" nests inside manifest entry \"{existing['src']}\""
            )


def _existing_entries(vault_root: Path, slug: str) -> List[Dict[str, str]]:
    if not (vault_root / slug / ".secrets.toml").is_file():
        return []
    return load_manifest_entries(vault_root, slug)


# --- sm link ------------------------------------------------------------------


def build_link_plan(
    entries: List[Dict[str, str]], vault_root: Path, project_root: Path
) -> List[Tuple[Dict[str, str], Path, Path, str]]:
    plan = []
    for entry in entries:
        src_abs = vault_root / entry["src"]
        dst_abs = project_root / entry["dst"]
        if not src_abs.exists():
            status = "missing"
        elif dst_abs.is_symlink():
            if dst_abs.resolve() == src_abs.resolve():
                expected = os.path.relpath(src_abs, dst_abs.parent)
                status = "ok" if os.readlink(dst_abs) == expected else "normalize"
            else:
                status = "relink"
        elif os.path.lexists(dst_abs):
            status = "conflict"
        else:
            status = "create"
        plan.append((entry, src_abs, dst_abs, status))
    return plan


def _vault_perm_issues(src_abs: Path, is_dir: bool) -> List[str]:
    issues = []
    mode = src_abs.stat().st_mode & 0o777
    if is_dir and mode != 0o700:
        issues.append(f"{src_abs} mode {oct(mode)} (expected 0o700)")
    if not is_dir and mode & 0o077:
        issues.append(f"{src_abs} mode {oct(mode)} (expected 0o600)")
    if is_dir:
        for root, _dirs, files in os.walk(src_abs):
            for name in files:
                child = Path(root) / name
                if not child.is_symlink() and child.stat().st_mode & 0o077:
                    issues.append(f"{child} readable by group/others (expected 0o600)")
    return issues


def cmd_link(args: argparse.Namespace, paths: Paths) -> int:
    vault_root = vault_secrets_root(paths)
    if getattr(args, "list_slugs", False):
        for slug in list_manifest_slugs(paths):
            print(slug)
        return 0

    slug = args.slug or ""
    if not _valid_slug(slug):
        print(f"{RED}❌ Invalid slug: {slug!r}{RESET}")
        available = list_manifest_slugs(paths)
        if available:
            print(f"{DIM}Available manifests: {', '.join(available)}{RESET}")
        return 2

    try:
        entries = load_manifest_entries(vault_root, slug)
    except FileNotFoundError:
        available = list_manifest_slugs(paths)
        print(f"{RED}❌ Manifest not found: {vault_root / slug / '.secrets.toml'}{RESET}")
        if available:
            print(f"{DIM}Available manifests: {', '.join(available)}{RESET}")
        print(f"{DIM}Run 'sm pull' first to fetch the vault, or create a manifest with 'sm add-link'.{RESET}")
        return 1
    except (ValueError, Exception) as exc:  # toml errors included
        print(f"{RED}❌ {exc}{RESET}")
        return 1

    project_root = Path(args.project).expanduser().resolve() if args.project else Path.cwd().resolve()
    if not project_root.is_dir():
        print(f"{RED}❌ Not a project directory: {project_root}{RESET}")
        return 1

    dsts = [entry["dst"] for entry in entries]
    problems, suggested = ignore_problems(project_root, dsts)
    mismatch = project_root.name != slug
    plan = build_link_plan(entries, vault_root, project_root)
    dry_run = bool(args.dry_run)
    check_only = bool(args.check)

    print(f"{BOLD}{CYAN}== sm link {slug} → {project_root} =={RESET}")

    if check_only:
        issues = 0
        if mismatch:
            issues += 1
            print(f"  {YELLOW}!{RESET} current folder name \"{project_root.name}\" differs from manifest \"{slug}\"")
        print_ignore_problems(problems, suggested)
        issues += len(problems)
        for entry, src_abs, dst_abs, status in plan:
            label = f"{entry['dst']} → {src_abs}"
            if status == "ok":
                print(f"  {GREEN}✔{RESET} {label}")
            elif status == "missing":
                issues += 1
                print(f"  {RED}✖{RESET} {label}  {DIM}(not in vault - run sm pull){RESET}")
            elif status == "conflict":
                issues += 1
                print(f"  {RED}✖{RESET} {label}  {DIM}(destination is a real file; move it manually: sm add-link){RESET}")
            elif status == "normalize":
                issues += 1
                print(f"  {YELLOW}!{RESET} {label}  {DIM}(not a direct relative link; sm link will fix it){RESET}")
            else:
                issues += 1
                print(f"  {YELLOW}!{RESET} {label}  {DIM}(link missing or wrong){RESET}")
            issues += len(_vault_perm_issues(src_abs, entry["type"] == "dir")) if src_abs.exists() else 0
        print(f"\n{'✔ everything is healthy' if not issues else f'⚠ {issues} problem(s) found'}\n")
        return 1 if issues else 0

    confirm_problems: List[str] = []
    if mismatch:
        confirm_problems.append(
            f"project folder name \"{project_root.name}\" differs from manifest \"{slug}\"; "
            f"links will be created inside {project_root}"
        )
        print(f"\n{YELLOW}⚠ Current folder name \"{project_root.name}\" differs from manifest \"{slug}\".{RESET}")
    if problems:
        print_ignore_problems(problems, suggested)
        confirm_problems.extend(problems)
    gate = confirm_gate(confirm_problems, yes=bool(args.yes), dry_run=dry_run)
    if gate is not None:
        return gate

    failures = 0
    for entry, src_abs, dst_abs, status in plan:
        is_dir = entry["type"] == "dir"
        label = f"{entry['dst']} → {entry['src']}"
        if status == "missing":
            failures += 1
            print(f"  {RED}✖{RESET} {label}  {DIM}(not in vault - run sm pull){RESET}")
        elif status == "conflict":
            failures += 1
            print(f"  {RED}✖{RESET} {label}  {DIM}(destination is a real file; refusing to touch: sm add-link {entry['dst']}){RESET}")
        elif status == "ok":
            print(f"  {GREEN}✔{RESET} {label}  {DIM}(already correct){RESET}")
        elif dry_run:
            verb = "make relative" if status == "normalize" else ("fix link" if status == "relink" else "create link")
            print(f"  {CYAN}•{RESET} {label}  {DIM}({verb} at {dst_abs}){RESET}")
        else:
            create_relative_link(src_abs, dst_abs, is_dir)
            verb = "made relative" if status == "normalize" else ("fixed" if status == "relink" else "created")
            print(f"  {GREEN}✔{RESET} {label}  {DIM}({verb}){RESET}")
    print("")
    return 1 if failures else 0


# --- sm add-link --------------------------------------------------------------


def cmd_add_link(args: argparse.Namespace, paths: Paths) -> int:
    vault_root = vault_secrets_root(paths)
    project_root = Path(args.project).expanduser().resolve() if args.project else Path.cwd().resolve()
    slug = args.slug or project_root.name
    if not _valid_slug(slug):
        print(f"{RED}❌ Invalid slug: {slug!r}{RESET}")
        return 2
    if not project_root.is_dir():
        print(f"{RED}❌ Not a project directory: {project_root}{RESET}")
        return 1

    given = Path(args.path).expanduser()
    source = given if given.is_absolute() else project_root / given
    source = Path(os.path.abspath(source))
    try:
        rel_path = source.relative_to(project_root)
    except ValueError:
        print(f"{RED}❌ Path is outside the project folder: {source}{RESET}")
        print(f"{DIM}sm add-link only moves files/folders inside the current project into the vault.{RESET}")
        return 1
    dst = rel_path.as_posix()
    if dst == ".":
        print(f"{RED}❌ Cannot link the whole project folder.{RESET}")
        return 1

    dry_run = bool(args.dry_run)
    try:
        entries = _existing_entries(vault_root, slug)
    except Exception as exc:
        print(f"{RED}❌ Existing manifest is unreadable: {exc}{RESET}")
        return 1

    action = ""
    src_rel = ""
    vault_dest = vault_root / slug / dst
    covering = next(
        (e for e in entries if dst == e["dst"] or dst.startswith(e["dst"] + "/")),
        None,
    )

    if os.path.lexists(source) and source.is_symlink():
        resolved = source.resolve()
        try:
            resolved_rel = resolved.relative_to(vault_root.resolve())
        except ValueError:
            print(f"{RED}❌ Link points outside the vault and cannot be adopted: {source} → {resolved}{RESET}")
            print(f"{DIM}Move its target into ~/.ssh/secrets first, or remove the link.{RESET}")
            return 1
        src_rel = resolved_rel.as_posix()
        is_dir = resolved.is_dir()
        if covering is not None and covering["dst"] != dst:
            if src_rel == covering["src"] or src_rel.startswith(covering["src"] + "/"):
                if os.readlink(source) != os.path.relpath(resolved, source.parent):
                    if dry_run:
                        print(f"{DIM}dry-run: link \"{dst}\" would become relative (covered by \"{covering['dst']}\"){RESET}")
                        return 0
                    problems, suggested = ignore_problems(project_root, [dst])
                    print_ignore_problems(problems, suggested)
                    gate = confirm_gate(problems, yes=bool(args.yes), dry_run=False)
                    if gate is not None:
                        return gate
                    create_relative_link(resolved, source, is_dir)
                    print(f"{GREEN}✔{RESET} \"{dst}\" made relative (covered by entry \"{covering['dst']}\"){RESET}")
                else:
                    print(f"{GREEN}✔{RESET} \"{dst}\" is already covered by entry \"{covering['dst']}\"; nothing to do")
                return 0
            print(f"{RED}❌ Link is under entry \"{covering['dst']}\" but points to \"{src_rel}\".{RESET}")
            return 1
        action = "adopt"
    elif os.path.lexists(source):
        if vault_dest.exists() or os.path.lexists(vault_dest):
            print(f"{RED}❌ Exists both in the project and in the vault: {vault_dest}{RESET}")
            print(f"{DIM}Refusing to touch either; resolve the conflict manually first.{RESET}")
            return 1
        src_rel = f"{slug}/{dst}"
        is_dir = source.is_dir()
        action = "move"
    elif vault_dest.exists():
        src_rel = f"{slug}/{dst}"
        is_dir = vault_dest.is_dir()
        action = "link-only"
    else:
        print(f"{RED}❌ Not found: {source}{RESET}")
        print(f"{DIM}It exists neither in the project nor in the vault ({vault_dest}).{RESET}")
        return 1

    try:
        _check_new_entry(entries, src_rel, dst)
    except ValueError as exc:
        print(f"{RED}❌ {exc}{RESET}")
        return 1

    problems, suggested = ignore_problems(project_root, [dst])
    mismatch = slug != project_root.name
    print(f"{BOLD}{CYAN}== sm add-link {dst} → ~/.ssh/secrets/{src_rel} =={RESET}")
    if problems:
        print_ignore_problems(problems, suggested)
    confirm_problems = list(problems)
    if mismatch:
        confirm_problems.append(
            f"slug \"{slug}\" differs from the current folder name \"{project_root.name}\""
        )
        print(f"\n{YELLOW}⚠ Slug \"{slug}\" differs from the current folder name \"{project_root.name}\".{RESET}")
    gate = confirm_gate(confirm_problems, yes=bool(args.yes), dry_run=dry_run)
    if gate is not None:
        return gate
    if dry_run:
        verb = {"move": "move to vault + link back", "adopt": "adopt into manifest", "link-only": "create link"}[action]
        print(f"  {CYAN}•{RESET} {dst} → {src_rel}  {DIM}({verb}){RESET}")
        return 0

    if action == "move":
        create_backup(paths, "pre-add-link")
        vault_dest.parent.mkdir(parents=True, exist_ok=True)
        apply_vault_permissions(vault_dest.parent)
        try:
            move_path(source, vault_dest)
        except OSError as exc:
            print(f"{RED}❌ Move to vault failed: {exc}{RESET}")
            return 1
        apply_vault_permissions(vault_dest)
        try:
            create_relative_link(vault_dest, source, is_dir)
        except OSError as exc:
            print(f"{RED}❌ Link creation failed ({exc}); moving the file back...{RESET}")
            try:
                move_path(vault_dest, source)
                apply_vault_permissions(source)
            except OSError:
                print(f"{RED}❌ Rollback also failed; the file is in the vault: {vault_dest}{RESET}")
            return 1
    else:
        src_abs = vault_root / src_rel
        if action == "link-only" or os.readlink(source) != os.path.relpath(src_abs, source.parent):
            create_relative_link(src_abs, source, is_dir)

    try:
        changed = upsert_manifest_entry(vault_root, slug, src_rel, dst, is_dir)
    except (ValueError, OSError) as exc:
        print(f"{RED}❌ Link created but manifest registration failed: {exc}{RESET}")
        print(f"{DIM}Run 'sm add-link {args.path}' again to adopt it.{RESET}")
        return 1

    print(f"{GREEN}✔{RESET} {dst} → ~/.ssh/secrets/{src_rel}"
          f"{' (registered in manifest)' if changed else ' (already in manifest)'}")
    print(f"{DIM}To distribute to other devices: sm push{RESET}\n")
    return 0


# ==============================================================================
# CLI
# ==============================================================================


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="sm",
        description="Unified SSH & Secrets Vault Manager (cloud push/pull, P2P sync).",
        epilog="Run 'sm doctor' to check dependencies and paths.",
    )
    parser.add_argument("--version", action="version", version=f"sm {VERSION}")
    parser.add_argument(
        "--root", metavar="DIR",
        help="Use DIR as a sandbox root (DIR/.ssh + DIR/state) instead of $HOME",
    )
    subparsers = parser.add_subparsers(dest="subcommand")

    push = subparsers.add_parser("push", aliases=["send"], help="Encrypt and upload local ~/.ssh to Cloud Vault")
    push.add_argument("--force", action="store_true",
                      help="Push even if another device advanced the cloud vault")

    pull = subparsers.add_parser("pull", aliases=["get"],
                                 help="Download, diff and apply a Cloud Vault snapshot")
    pull.add_argument("-v", "--version", type=int, default=None, help="Cloud snapshot version (1-5)")
    pull.add_argument("-n", "--dry-run", action="store_true", help="Preview changes without writing")
    pull.add_argument("-y", "--yes", action="store_true", help="Apply without confirmation")
    pull.add_argument("-d", "--diff", action="store_true", help="Show side-by-side diff (VS Code if available, else nvim)")
    pull.add_argument("--prune", action="store_true",
                      help="Delete local files that are not in the snapshot (off by default)")

    sync = subparsers.add_parser("sync", help="P2P mesh sync ~/.ssh with peer devices")
    sync.add_argument("peer", nargs="?", default="", help="Specific peer (e.g. s24) or empty for all")
    sync.add_argument("-n", "--dry-run", action="store_true", help="Preview differences without writing")
    sync.add_argument("-d", "--diff", action="store_true", help="Show side-by-side diff (VS Code if available, else nvim)")
    sync.add_argument("-m", "--mirror", action="store_true", help="Push and delete extra files on the peer")
    sync.add_argument("--allow-remote", action="store_true",
                      help="Allow writing to the peer while running with --root")

    subparsers.add_parser("status", help="Compare local ~/.ssh with the latest cloud snapshot")
    subparsers.add_parser("history", help="List cloud snapshot versions")

    purge = subparsers.add_parser("purge", help="Delete all historical cloud snapshots")
    purge.add_argument("-y", "--yes", action="store_true", help="Delete without confirmation")

    rekey = subparsers.add_parser("rekey", help="Re-encrypt the vault with a new master passphrase")
    rekey.add_argument("--force", action="store_true", help="Ignore the rev conflict check")
    rekey.add_argument("--keep-history", action="store_true",
                       help="Keep old snapshots (openable with the old passphrase)")
    rekey.add_argument("--purge", action="store_true",
                       help="Delete old snapshots without asking")
    subparsers.add_parser("backup", help="List local backups")

    restore = subparsers.add_parser("restore", help="Restore a local backup into ~/.ssh")
    restore.add_argument("target", nargs="?", default="latest", help="Backup name, index or 'latest'")
    restore.add_argument("--keep-extra", action="store_true",
                         help="Keep local files that are missing from the backup")
    restore.add_argument("-y", "--yes", action="store_true", help="Restore without confirmation")

    undo = subparsers.add_parser("undo", help="Undo the last write (restore the newest backup)")
    undo.add_argument("-y", "--yes", action="store_true", help="Restore without confirmation")

    subparsers.add_parser("doctor", help="Check dependencies, paths, permissions and connectivity")

    link = subparsers.add_parser(
        "link",
        help="Create project symlinks from the vault-side manifest of a slug",
    )
    link.add_argument("slug", nargs="?", default=None,
                      help="Project slug = folder name under ~/.ssh/secrets (Tab completes them)")
    link.add_argument("project", nargs="?", default=None,
                      help="Project directory (default: current directory)")
    link.add_argument("-n", "--dry-run", action="store_true", help="Preview without writing")
    link.add_argument("--check", action="store_true", help="Report only; exit nonzero on any problem")
    link.add_argument("-y", "--yes", action="store_true",
                      help="Skip second confirmation (slug mismatch / ignore coverage)")
    link.add_argument("--list", action="store_true", dest="list_slugs",
                      help="List manifest slugs and exit (shell completion helper)")

    add_link = subparsers.add_parser(
        "add-link",
        help="Move a project file/dir into the vault, link it back, register it in the manifest",
    )
    add_link.add_argument("path", help="File or directory inside the project (e.g. .env)")
    add_link.add_argument("--slug", default=None,
                          help="Vault slug (default: current folder name)")
    add_link.add_argument("--project", default=None,
                          help="Project directory (default: current directory)")
    add_link.add_argument("-n", "--dry-run", action="store_true", help="Preview without writing")
    add_link.add_argument("-y", "--yes", action="store_true",
                          help="Skip second confirmation (slug mismatch / ignore coverage)")
    return parser


def main(argv: Optional[List[str]] = None) -> int:
    args = build_parser().parse_args(argv)
    if not args.subcommand:
        build_parser().print_help()
        return 0

    paths = build_paths(args.root)
    command = args.subcommand

    if command in ("push", "send"):
        return cmd_push(args, paths)
    if command in ("pull", "get"):
        return cmd_pull(args, paths)
    if command == "sync":
        return cmd_sync(args, paths)
    if command == "status":
        return cmd_status(args, paths)
    if command == "history":
        return cmd_history(args, paths)
    if command == "purge":
        return cmd_purge(args, paths)
    if command == "rekey":
        return cmd_rekey(args, paths)
    if command == "backup":
        return cmd_backup(args, paths)
    if command == "restore":
        return cmd_restore(args, paths)
    if command == "undo":
        return cmd_undo(args, paths)
    if command == "doctor":
        return cmd_doctor(args, paths)
    if command == "link":
        return cmd_link(args, paths)
    if command == "add-link":
        return cmd_add_link(args, paths)

    build_parser().print_help()
    return 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print("\nAborted.")
        sys.exit(130)
