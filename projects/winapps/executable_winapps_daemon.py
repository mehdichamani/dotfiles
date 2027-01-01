#!/usr/bin/env python3
"""
WinApps Event-Driven Hyprland Idle Daemon
Listens to Hyprland's UNIX domain socket (.socket2.sock) for zero-CPU event monitoring.
Manages an idle countdown when no Windows VM session is active, sends Omarchy desktop
notifications, and pauses the container after the configured timeout.

Session detection is intentionally broader than window classes: it also counts
established RDP (3389) and VNC (8006) connections, so clients such as Remmina or
the web console are tracked as well.
"""

import os
import sys
import json
import time
import socket
import struct
import select
import signal
import shutil
import subprocess
import threading
from pathlib import Path

PROJECT_DIR = Path(__file__).resolve().parent
if str(PROJECT_DIR) not in sys.path:
    sys.path.insert(0, str(PROJECT_DIR))
import winapps_backend as wb

DEFAULT_IDLE_TIMEOUT_SECONDS = 1800  # 30 minutes
WARN_TIMEOUT_SECONDS = 300           # 5 minutes remaining
MIN_TIMEOUT_SECONDS = 60

# The daemon is deliberately lazy: the timer loop wakes at most every
# CHECK_INTERVAL_SECONDS (or immediately when another thread signals a
# change), the idle countdown is derived from a stored deadline instead of
# per-second decrements, and state.json is rewritten on changes plus a
# STATE_HEARTBEAT_SECONDS heartbeat. Precision to the second is not needed
# for a multi-minute idle timeout.
CHECK_INTERVAL_SECONDS = 30
STATE_HEARTBEAT_SECONDS = 60
CONTAINER_REFRESH_SECONDS = 60      # safety net; docker events push sooner

CONFIG_DIR = Path.home() / ".config" / "winapps"
CONFIG_FILE = CONFIG_DIR / "daemon_config.json"
CMD_SOCK = CONFIG_DIR / "daemon.sock"

RUNTIME_DIR = Path(os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}") / "winapps"
STATE_FILE = RUNTIME_DIR / "state.json"

ICON_PATH = PROJECT_DIR / "winapps.png"
CONTAINER_NAME = "WinApps"

# Target window classes / titles for FreeRDP windows (kept as a complement to
# TCP session detection below).
WINDOW_TARGETS = ("xfreerdp", "xfreerdp3", "wlfreerdp", "freerdp", "rail:")

# Local ports whose established connections mean a live Windows session.
SESSION_PORTS = {3389, 8006}
TCP_STATE_ESTABLISHED = "01"


def count_established_sessions(paths=None, ports=None):
    """Count established sockets whose *local* port is one of ``ports``.

    Parses /proc/net/tcp and /proc/net/tcp6. Each host-side connection from a
    client to the docker-proxy port shows up here with the service port as the
    local port, which covers xfreerdp, Remmina, rdesktop and the noVNC console.
    """
    ports = SESSION_PORTS if ports is None else ports
    paths = ("/proc/net/tcp", "/proc/net/tcp6") if paths is None else paths
    total = 0
    for path in paths:
        try:
            lines = Path(path).read_text().splitlines()[1:]
        except OSError:
            continue
        for line in lines:
            fields = line.split()
            if len(fields) < 4 or fields[3] != TCP_STATE_ESTABLISHED:
                continue
            try:
                local_port = int(fields[1].rsplit(":", 1)[1], 16)
            except (ValueError, IndexError):
                continue
            if local_port in ports:
                total += 1
    return total


def _decode_proc_ip(hex_addr: str, ipv6: bool = False) -> str:
    """Decode a /proc/net/tcp{,6} address (little-endian words)."""
    if ipv6:
        raw = bytes.fromhex(hex_addr)
        addr = socket.inet_ntop(
            socket.AF_INET6,
            b"".join(raw[i:i + 4][::-1] for i in range(0, 16, 4)),
        )
        if addr.startswith("::ffff:"):
            addr = addr[7:]
        return addr
    return socket.inet_ntoa(struct.pack("<L", int(hex_addr, 16)))


def count_established_sessions_to_hosts(hosts, paths=None, ports=None):
    """Count established sockets to remote VM addresses.

    Covers Proxmox VMs and local macvlan containers/guests: the local socket
    is an outgoing connection with an ephemeral local port and the VM IP as
    the remote address.
    """
    hosts = {str(h) for h in (hosts or []) if h}
    if not hosts:
        return 0
    ports = SESSION_PORTS if ports is None else ports
    paths = ("/proc/net/tcp", "/proc/net/tcp6") if paths is None else paths
    total = 0
    for path in paths:
        path_str = str(path)
        is_v6 = path_str.endswith("tcp6")
        try:
            lines = Path(path).read_text().splitlines()[1:]
        except OSError:
            continue
        for line in lines:
            fields = line.split()
            if len(fields) < 4 or fields[3] != TCP_STATE_ESTABLISHED:
                continue
            try:
                rem_addr, rem_port = fields[2].split(":")
                if int(rem_port, 16) not in ports:
                    continue
                if _decode_proc_ip(rem_addr, is_v6) in hosts:
                    total += 1
            except (ValueError, IndexError, OSError):
                continue
    return total


class WinAppsDaemon:
    def __init__(self):
        self.running = True
        self.open_windows = set()
        self.state = "stopped"  # "active", "idle", "disabled", "paused", "stopped"
        self.base_timeout_seconds = self.load_base_timeout()
        self.remaining_seconds = self.base_timeout_seconds
        self.warn_sent = False
        self.had_active_windows = False
        self.sessions = 0
        self.container_status = "none"
        self.paused_by_suspend = False
        self.lock = threading.RLock()
        try:
            self.backend = wb.get_backend()
        except Exception as exc:
            print(f"[WARN] Failed to initialize backend, using local: {exc}", file=sys.stderr)
            self.backend = wb.LocalBackend()
        self.backend_name = self.backend.name
        # Monotonic deadline for the idle countdown (None when not counting).
        self.deadline = None
        # Other threads set this to wake the timer loop immediately on change.
        self.wakeup = threading.Event()
        self.wakeup.set()  # first check runs right away
        self._last_container_refresh = 0.0
        self._last_state_write = 0.0

    # ------------------------------------------------------------------ config
    def load_base_timeout(self) -> int:
        try:
            if CONFIG_FILE.exists():
                cfg = json.loads(CONFIG_FILE.read_text())
                val = int(cfg.get("base_timeout_seconds", DEFAULT_IDLE_TIMEOUT_SECONDS))
                return max(MIN_TIMEOUT_SECONDS, val)
        except Exception as e:
            print(f"[WARN] Failed to load config: {e}", file=sys.stderr)
        return DEFAULT_IDLE_TIMEOUT_SECONDS

    def save_base_timeout(self, seconds: int):
        try:
            CONFIG_FILE.parent.mkdir(parents=True, exist_ok=True)
            data = {"base_timeout_seconds": seconds}
            CONFIG_FILE.write_text(json.dumps(data, indent=2))
        except Exception as e:
            print(f"[ERROR] Failed to save config: {e}", file=sys.stderr)

    # ------------------------------------------------------------- state files
    def write_state(self):
        with self.lock:
            data = {
                "state": self.state,
                "remaining": self.remaining_seconds,
                "base_timeout": self.base_timeout_seconds,
                "active_windows": len(self.open_windows),
                "sessions": self.sessions,
                "container": self.container_status,
                "timestamp": int(time.time()),
            }
            try:
                RUNTIME_DIR.mkdir(parents=True, exist_ok=True, mode=0o700)
                temp_file = STATE_FILE.with_name(f".state.{os.getpid()}.tmp")
                temp_file.write_text(json.dumps(data))
                os.chmod(temp_file, 0o600)
                os.replace(temp_file, STATE_FILE)
                self._last_state_write = time.monotonic()
            except Exception:
                pass

    # ---------------------------------------------------------------- docker
    def get_container_status(self) -> str:
        """Returns VM status: 'running', 'paused', 'exited' or 'none'."""
        try:
            status = self.backend.main_status()
            return status or "none"
        except Exception:
            return "none"

    def refresh_container_status(self) -> str:
        self.container_status = self.get_container_status()
        return self.container_status

    def proxmox_event_loop(self):
        """Poll the Proxmox VM status periodically (SSH-backed backend)."""
        while self.running:
            try:
                status = self.get_container_status()
                changed = status != self.container_status
                self.container_status = status
                self._last_container_refresh = time.monotonic()
                if changed:
                    print(f"[INFO] proxmox status: {status}", flush=True)
                    self.wakeup.set()
            except Exception as e:
                print(f"[WARN] proxmox status poll error: {e}", file=sys.stderr)
            time.sleep(10)

    def docker_event_loop(self):
        """Track container state through `docker events` instead of polling."""
        if self.backend_name != "local":
            self.proxmox_event_loop()
            return
        while self.running:
            proc = None
            try:
                proc = subprocess.Popen(
                    [
                        "docker", "events",
                        "--filter", f"container={CONTAINER_NAME}",
                        "--format", "{{.Action}}",
                    ],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.DEVNULL,
                    text=True,
                    bufsize=1,
                )
                self.refresh_container_status()
                self._last_container_refresh = time.monotonic()
                self.wakeup.set()
                for line in proc.stdout:
                    if not self.running:
                        break
                    action = line.strip()
                    if action:
                        print(f"[INFO] docker event: {action}")
                        self.refresh_container_status()
                        self._last_container_refresh = time.monotonic()
                        self.wakeup.set()
            except Exception as e:
                print(f"[WARN] docker events stream error: {e}", file=sys.stderr)
            finally:
                if proc is not None:
                    try:
                        proc.terminate()
                        proc.wait(timeout=2)
                    except Exception:
                        pass
            if self.running:
                time.sleep(2)

    # ---------------------------------------------------------- notifications
    def send_notification(self, title: str, body: str, urgency: str = "normal", icon: str = None):
        if icon is None:
            icon = str(ICON_PATH) if ICON_PATH.exists() else "winapps"
        try:
            subprocess.run(
                [
                    "notify-send",
                    "-a", "WinApps",
                    "-u", urgency,
                    "-i", icon,
                    title,
                    body,
                ],
                check=False,
            )
        except Exception as e:
            print(f"[ERROR] Failed to send notification: {e}", file=sys.stderr)

    # --------------------------------------------------------- power actions
    def pause_container(self, reason: str = "inactivity"):
        if self.get_container_status() != "running":
            self.refresh_container_status()
            return
        print(f"[INFO] Pausing Windows VM ({reason})...")
        try:
            self.backend.pause_main()
        except Exception as e:
            print(f"[WARN] Failed to pause Windows VM: {e}", file=sys.stderr)
            return
        self.container_status = "paused"
        self.send_notification(
            "Windows VM Paused",
            "VM paused to free resources. Resume is instantaneous."
            if self.backend_name != "local"
            else "Container paused to free resources. Resume is instantaneous.",
            urgency="normal",
        )
        with self.lock:
            self.state = "paused"
            self.remaining_seconds = 0
            self.deadline = None
            self.write_state()

    def resume_container(self, notify: bool = True):
        if self.get_container_status() != "paused":
            self.refresh_container_status()
            return False
        print("[INFO] Resuming paused Windows VM...")
        try:
            self.backend.resume_main()
        except Exception as e:
            print(f"[WARN] Failed to resume Windows VM: {e}", file=sys.stderr)
            return False
        self.container_status = "running"
        self.paused_by_suspend = False
        if notify:
            self.send_notification(
                "Windows VM Resumed",
                "Container resumed.",
                urgency="normal",
            )
        with self.lock:
            self.state = "idle"
            self.remaining_seconds = self.base_timeout_seconds
            self.warn_sent = False
            self.deadline = time.monotonic() + self.remaining_seconds
            self.write_state()
        return True

    def stop_container(self):
        print("[INFO] Stopping Windows VM...")
        self.send_notification(
            "Windows VM Stopped",
            "Windows VM stopped." if self.backend_name != "local" else "Windows container stopped.",
            urgency="normal",
        )
        try:
            self.backend.stop_main()
        except Exception as e:
            print(f"[WARN] Failed to stop Windows VM: {e}", file=sys.stderr)
        self.container_status = "exited"
        with self.lock:
            self.state = "stopped"
            self.deadline = None
            self.write_state()

    # ------------------------------------------------------------- hyprland
    @staticmethod
    def find_hyprland_socket():
        """Re-resolve the socket on every attempt so Hyprland restarts are handled."""
        runtime = Path(os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}")
        candidates = []
        his = os.environ.get("HYPRLAND_INSTANCE_SIGNATURE")
        if his:
            candidates.append(runtime / "hypr" / his / ".socket2.sock")

        hypr_root = runtime / "hypr"
        try:
            if hypr_root.is_dir():
                instances = sorted(
                    hypr_root.iterdir(),
                    key=lambda p: p.stat().st_mtime,
                    reverse=True,
                )
                for instance in instances:
                    sock = instance / ".socket2.sock"
                    if sock.exists():
                        candidates.append(sock)
        except OSError:
            pass

        for candidate in candidates:
            if candidate.exists():
                return candidate
        return None

    def sync_initial_windows(self):
        """Scan current Hyprland clients and replace the tracked window set."""
        windows = set()
        try:
            res = subprocess.run(
                ["hyprctl", "clients", "-j"],
                capture_output=True,
                text=True,
                check=False,
            )
            if res.returncode == 0 and res.stdout.strip():
                for client in json.loads(res.stdout):
                    cls = (client.get("class") or "").lower()
                    addr = client.get("address")
                    if addr and any(target in cls for target in WINDOW_TARGETS):
                        windows.add(addr)
        except Exception as e:
            print(f"[WARN] Initial client scan failed: {e}", file=sys.stderr)
        with self.lock:
            self.open_windows = windows
            if windows:
                self.had_active_windows = True

    def hyprland_event_loop(self):
        """Connects to Hyprland's UNIX domain socket (.socket2.sock) for instant events."""
        while self.running:
            sock_path = self.find_hyprland_socket()
            if sock_path is None:
                time.sleep(2)
                continue

            try:
                s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                s.connect(str(sock_path))
                print(f"[INFO] Connected to Hyprland event socket: {sock_path}")
                self.sync_initial_windows()
                buf = ""

                while self.running:
                    ready, _, _ = select.select([s], [], [], 2.0)
                    if not ready:
                        continue

                    chunk = s.recv(4096).decode("utf-8", errors="ignore")
                    if not chunk:
                        break

                    buf += chunk
                    while "\n" in buf:
                        line, buf = buf.split("\n", 1)
                        self.process_hypr_event(line.strip())
                try:
                    s.close()
                except Exception:
                    pass

            except Exception as e:
                print(f"[WARN] Hyprland socket error: {e}. Reconnecting...", file=sys.stderr)
            time.sleep(2)

    def process_hypr_event(self, event_line: str):
        if not event_line or ">>" not in event_line:
            return

        event_type, event_data = event_line.split(">>", 1)

        # Event: openwindow>>WINDOWADDRESS,WORKSPACE,WINDOWCLASS,WINDOWTITLE
        if event_type == "openwindow":
            parts = event_data.split(",")
            if len(parts) >= 3:
                addr = parts[0]
                cls = parts[2].lower()
                if any(target in cls for target in WINDOW_TARGETS):
                    with self.lock:
                        self.open_windows.add(addr)
                        print(f"[INFO] WinApps window opened: {addr} ({cls})")
                        self.state = "active"
                        self.remaining_seconds = self.base_timeout_seconds
                        self.warn_sent = False
                        self.deadline = None
                        self.write_state()
                    self.wakeup.set()

        # Event: closewindow>>WINDOWADDRESS
        elif event_type == "closewindow":
            addr = event_data.strip()
            with self.lock:
                if addr in self.open_windows:
                    self.open_windows.remove(addr)
                    print(f"[INFO] WinApps window closed: {addr}. Remaining windows: {len(self.open_windows)}")
                    self.write_state()
                    self.wakeup.set()

    # ---------------------------------------------------------- suspend hook
    def on_suspend_prepare(self, sleeping: bool):
        if sleeping:
            if self.container_status == "running":
                print("[INFO] Host is going to sleep; pausing Windows VM...")
                try:
                    self.backend.pause_main()
                except Exception as e:
                    print(f"[WARN] Failed to pause Windows VM on sleep: {e}", file=sys.stderr)
                self.container_status = "paused"
                self.paused_by_suspend = True
        else:
            if self.paused_by_suspend:
                print("[INFO] Host woke up; resuming Windows VM...")
                try:
                    self.backend.resume_main()
                except Exception as e:
                    print(f"[WARN] Failed to resume Windows VM on wake: {e}", file=sys.stderr)
                self.container_status = "running"
                self.paused_by_suspend = False
                with self.lock:
                    self.remaining_seconds = self.base_timeout_seconds
                    self.warn_sent = False
                    self.write_state()
        self.wakeup.set()

    def logind_monitor_loop(self):
        """Watch logind's PrepareForSleep signal without extra Python dependencies."""
        if not shutil.which("dbus-monitor"):
            print("[WARN] dbus-monitor not found; suspend handling disabled", file=sys.stderr)
            return

        rule = (
            "type='signal',interface='org.freedesktop.login1.Manager',"
            "member='PrepareForSleep'"
        )
        while self.running:
            proc = None
            try:
                proc = subprocess.Popen(
                    ["dbus-monitor", "--system", rule],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.DEVNULL,
                    text=True,
                    bufsize=1,
                )
                expect_boolean = False
                for line in proc.stdout:
                    if not self.running:
                        break
                    if "member=PrepareForSleep" in line:
                        expect_boolean = True
                        continue
                    if expect_boolean:
                        value = line.strip().lower()
                        if value.startswith("boolean"):
                            self.on_suspend_prepare(value.endswith("true"))
                            expect_boolean = False
            except Exception as e:
                print(f"[WARN] logind monitor error: {e}", file=sys.stderr)
            finally:
                if proc is not None:
                    try:
                        proc.terminate()
                        proc.wait(timeout=2)
                    except Exception:
                        pass
            if self.running:
                time.sleep(5)

    # -------------------------------------------------------------- commands
    def handle_command(self, cmd: str):
        cmd = cmd.strip()
        print(f"[INFO] Received command: {cmd}")
        lower_cmd = cmd.lower()
        with self.lock:
            if lower_cmd == "reset":
                self.remaining_seconds = self.base_timeout_seconds
                self.warn_sent = False
                if self.state in ("disabled", "stopped"):
                    if self.is_container_running():
                        self.state = "idle"
                if self.state == "idle":
                    self.deadline = time.monotonic() + self.remaining_seconds
                mins = max(1, round(self.base_timeout_seconds / 60))
                self.send_notification(
                    "Idle Timer Reset",
                    f"Shutdown timeout reset to {mins} minutes.",
                )
                self.write_state()
            elif lower_cmd == "cancel":
                self.state = "disabled"
                self.deadline = None
                self.send_notification(
                    "Auto-Shutdown Disabled (Indefinite)",
                    "Windows VM container will remain running indefinitely for this session.",
                )
                self.write_state()
            elif lower_cmd.startswith("set_timeout"):
                # Format: set_timeout <minutes>
                parts = lower_cmd.split()
                if len(parts) >= 2:
                    try:
                        mins = int(parts[1])
                        if mins > 0:
                            new_sec = mins * 60
                            self.base_timeout_seconds = new_sec
                            self.save_base_timeout(new_sec)
                            if self.state != "disabled":
                                self.remaining_seconds = new_sec
                                self.warn_sent = False
                                if self.state == "idle":
                                    self.deadline = time.monotonic() + new_sec
                            self.send_notification(
                                "Base Timeout Updated",
                                f"Default idle timer set to {mins} minutes.",
                            )
                            self.write_state()
                    except ValueError:
                        pass
            elif lower_cmd.startswith("set_current"):
                # Format: set_current <minutes>
                parts = lower_cmd.split()
                if len(parts) >= 2:
                    try:
                        mins = int(parts[1])
                        if mins > 0:
                            new_sec = mins * 60
                            if self.state == "disabled":
                                self.state = "idle"
                            self.remaining_seconds = new_sec
                            self.warn_sent = False
                            if self.state == "idle":
                                self.deadline = time.monotonic() + new_sec
                            self.send_notification(
                                "Timer Updated",
                                f"Current session timer set to {mins} minutes.",
                            )
                            self.write_state()
                    except ValueError:
                        pass
            elif lower_cmd in ("resume", "unpause"):
                self.resume_container()
            elif lower_cmd == "pause":
                self.pause_container(reason="manual command")
            elif lower_cmd == "stop":
                self.stop_container()
        self.wakeup.set()

    def is_container_running(self) -> bool:
        return self.get_container_status() == "running"

    def command_listener_loop(self):
        """Listens for manual commands via UNIX domain socket."""
        sock_file = str(CMD_SOCK)
        CMD_SOCK.parent.mkdir(parents=True, exist_ok=True)
        try:
            if os.path.exists(sock_file):
                os.unlink(sock_file)
        except Exception:
            pass

        try:
            server_sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            server_sock.bind(sock_file)
            os.chmod(sock_file, 0o600)
            server_sock.listen(5)
            server_sock.settimeout(1.0)
        except Exception as e:
            print(f"[ERROR] Failed to bind server socket {sock_file}: {e}", file=sys.stderr)
            return

        while self.running:
            try:
                conn, _ = server_sock.accept()
                with conn:
                    data = conn.recv(1024).decode("utf-8", errors="ignore")
                    if data:
                        self.handle_command(data)
            except socket.timeout:
                continue
            except Exception as e:
                print(f"[WARN] Connection error in command listener: {e}", file=sys.stderr)

        try:
            server_sock.close()
        except Exception:
            pass
        try:
            if os.path.exists(sock_file):
                os.unlink(sock_file)
        except Exception:
            pass

    # ---------------------------------------------------------------- timer
    def timer_loop(self):
        while self.running:
            # Sleep until woken by an event (window, docker, command or
            # suspend activity) or CHECK_INTERVAL_SECONDS elapses.
            self.wakeup.wait(timeout=CHECK_INTERVAL_SECONDS)
            self.wakeup.clear()
            now = time.monotonic()

            # The docker events thread keeps this current; the periodic refresh
            # only covers missed events (daemon restarts, docker restarts).
            if (
                now - self._last_container_refresh >= CONTAINER_REFRESH_SECONDS
                or self.container_status == "none"
            ):
                self.refresh_container_status()
                self._last_container_refresh = now

            status = self.container_status
            if status == "running":
                if self.backend_name == "local":
                    # Keep legacy loopback docker-proxy detection as a fallback
                    # and add direct macvlan guest/container IP connections.
                    self.sessions = count_established_sessions()
                    try:
                        hosts = self.backend.session_ips()
                        if hosts:
                            self.sessions += count_established_sessions_to_hosts(hosts)
                    except Exception:
                        pass
                else:
                    try:
                        self.sessions = count_established_sessions_to_hosts(
                            self.backend.session_ips()
                        )
                    except Exception:
                        self.sessions = 0
            else:
                self.sessions = 0

            if status == "paused":
                with self.lock:
                    if self.state != "paused":
                        self.state = "paused"
                        self.remaining_seconds = 0
                        self.deadline = None
                        self.write_state()

            elif status != "running":
                with self.lock:
                    if self.state != "stopped":
                        self.state = "stopped"
                        self.remaining_seconds = self.base_timeout_seconds
                        self.had_active_windows = False
                        self.deadline = None
                        self.write_state()

            else:
                with self.lock:
                    active = bool(self.open_windows) or self.sessions > 0
                    if active:
                        # A Windows session is currently in use
                        self.had_active_windows = True
                        self.deadline = None
                        if self.state != "active":
                            self.state = "active"
                            self.remaining_seconds = self.base_timeout_seconds
                            self.warn_sent = False
                            self.write_state()
                    elif self.state != "disabled":
                        # No session/window open, container is running
                        if self.state != "idle":
                            prev_state = self.state
                            # Transition to idle
                            self.state = "idle"
                            self.remaining_seconds = self.base_timeout_seconds
                            self.warn_sent = False
                            self.deadline = now + self.remaining_seconds
                            self.write_state()
                            # Only notify if windows were actually open before and just closed
                            if self.had_active_windows or prev_state == "active":
                                mins = max(1, round(self.base_timeout_seconds / 60))
                                self.send_notification(
                                    "Windows Apps Closed",
                                    f"{mins}-minute idle countdown started. Container will pause when timer expires.",
                                    urgency="normal",
                                )

                        # The countdown is derived from the stored deadline
                        # instead of per-second decrements; being up to one
                        # check interval late does not matter for this timer.
                        if self.deadline is None:
                            self.deadline = now + max(0, self.remaining_seconds)
                        self.remaining_seconds = max(0, int(self.deadline - now))

                        # 5 minute reminder warning
                        if not self.warn_sent and 0 < self.remaining_seconds <= WARN_TIMEOUT_SECONDS:
                            self.warn_sent = True
                            self.send_notification(
                                "Windows VM Pause Warning",
                                "Only 5 minutes remaining before Windows container pauses due to inactivity.",
                                urgency="critical",
                            )

                        if self.remaining_seconds <= 0:
                            self.pause_container()

            # Heartbeat so bar widgets can tell the daemon is alive; the
            # transitions above already write the state file immediately.
            if now - self._last_state_write >= STATE_HEARTBEAT_SECONDS:
                with self.lock:
                    self.write_state()


def main():
    daemon = WinAppsDaemon()
    daemon.sync_initial_windows()
    daemon.write_state()

    def handle_sig(sig, frame):
        daemon.running = False
        # Save a final accurate state so utilities do not show a stale
        # "running" container after `down` stops the VM and the daemon.
        try:
            status = daemon.backend.main_status() or "none"
            daemon.container_status = status
            if status != "running" and daemon.state not in ("disabled",):
                daemon.state = "paused" if status == "paused" else "stopped"
            daemon.write_state()
        except Exception:
            pass
        sys.exit(0)

    signal.signal(signal.SIGINT, handle_sig)
    signal.signal(signal.SIGTERM, handle_sig)

    threads = [
        threading.Thread(target=daemon.timer_loop, daemon=True),
        threading.Thread(target=daemon.command_listener_loop, daemon=True),
        threading.Thread(target=daemon.docker_event_loop, daemon=True),
        threading.Thread(target=daemon.logind_monitor_loop, daemon=True),
    ]
    for thread in threads:
        thread.start()

    print(f"[INFO] WinApps Hyprland Socket2 Daemon initialized (backend: {daemon.backend_name}).")
    daemon.hyprland_event_loop()


if __name__ == "__main__":
    main()
