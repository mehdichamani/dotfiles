#!/usr/bin/env python3
"""Unit tests for the WinApps idle daemon (no Docker/Hyprland required)."""

import importlib.util
import os
import stat
import tempfile
import unittest
from pathlib import Path

DAEMON_PATH = Path(__file__).resolve().parent.parent / "winapps_daemon.py"
if not DAEMON_PATH.exists():
    # chezmoi source tree stores executables with an `executable_` prefix.
    DAEMON_PATH = DAEMON_PATH.with_name("executable_winapps_daemon.py")
spec = importlib.util.spec_from_file_location("winapps_daemon", DAEMON_PATH)
daemon = importlib.util.module_from_spec(spec)
spec.loader.exec_module(daemon)


class SessionDetectionTests(unittest.TestCase):
    def write_net(self, directory, name, lines):
        path = Path(directory) / name
        header = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt\n"
        path.write_text(header + "\n".join(lines) + "\n")
        return path

    def test_counts_established_rdp_and_vnc(self):
        with tempfile.TemporaryDirectory() as tmp:
            tcp = self.write_net(tmp, "tcp", [
                # local 127.0.0.1:3389 established -> RDP session
                "   0: 0100007F:0D3D 0100007F:C350 01 00000000:00000000 00:00000000 00000000",
                # local 127.0.0.1:8006 established -> VNC session
                "   1: 0100007F:1F46 0100007F:C351 01 00000000:00000000 00:00000000 00000000",
                # listening socket must not count
                "   2: 0100007F:0D3D 00000000:0000 0A 00000000:00000000 00:00000000 00000000",
                # unrelated established port
                "   3: 0100007F:1F90 0100007F:C352 01 00000000:00000000 00:00000000 00000000",
            ])
            self.assertEqual(daemon.count_established_sessions(paths=(tcp,)), 2)

    def test_tcp6_and_missing_files_are_safe(self):
        with tempfile.TemporaryDirectory() as tmp:
            tcp6 = self.write_net(tmp, "tcp6", [
                "   0: 00000000000000000000000001000000:0D3D 00000000000000000000000001000000:C350 01 00000000:00000000 00:00000000 00000000",
            ])
            self.assertEqual(daemon.count_established_sessions(paths=(tcp6,)), 1)
            self.assertEqual(daemon.count_established_sessions(paths=(Path(tmp) / "missing",)), 0)

    def test_remote_proxmox_session_detection(self):
        with tempfile.TemporaryDirectory() as tmp:
            # Outgoing connection from 127.0.0.1 ephemeral port to
            # 192.168.1.103:3389 (the Proxmox VM RDP listener).
            tcp = self.write_net(tmp, "tcp", [
                "   0: 0100007F:C350 6701A8C0:0D3D 01 00000000:00000000 00:00000000 00000000",
                # Same VM IP but unrelated port must not count.
                "   1: 0100007F:C351 6701A8C0:1F90 01 00000000:00000000 00:00000000 00000000",
                # Different host on 3389 must not count.
                "   2: 0100007F:C352 6601A8C0:0D3D 01 00000000:00000000 00:00000000 00000000",
            ])
            self.assertEqual(
                daemon.count_established_sessions_to_hosts({"192.168.1.103"}, paths=(tcp,)), 1
            )
            self.assertEqual(
                daemon.count_established_sessions_to_hosts(set(), paths=(tcp,)), 0
            )


class TimeoutConfigTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.original_config = daemon.CONFIG_FILE
        daemon.CONFIG_FILE = Path(self.tmp.name) / "daemon_config.json"
        self.addCleanup(setattr, daemon, "CONFIG_FILE", self.original_config)

    def test_save_base_timeout_keeps_command_socket(self):
        sock_path = Path(self.tmp.name) / "daemon.sock"
        sock_path.touch()
        WinAppsDaemon = daemon.WinAppsDaemon()
        WinAppsDaemon.save_base_timeout(600)
        self.assertTrue(sock_path.exists(), "save_base_timeout must not delete the command socket")
        self.assertEqual(WinAppsDaemon.load_base_timeout(), 600)

    def test_state_file_is_private_and_atomic(self):
        runtime = Path(self.tmp.name) / "runtime"
        original_state = daemon.STATE_FILE
        original_runtime = daemon.RUNTIME_DIR
        daemon.RUNTIME_DIR = runtime
        daemon.STATE_FILE = runtime / "state.json"
        self.addCleanup(setattr, daemon, "STATE_FILE", original_state)
        self.addCleanup(setattr, daemon, "RUNTIME_DIR", original_runtime)

        WinAppsDaemon = daemon.WinAppsDaemon()
        WinAppsDaemon.write_state()
        self.assertTrue(daemon.STATE_FILE.exists())
        mode = stat.S_IMODE(os.stat(daemon.STATE_FILE).st_mode)
        self.assertEqual(mode, 0o600)
        self.assertIn('"state"', daemon.STATE_FILE.read_text())


if __name__ == "__main__":
    unittest.main()
