#!/usr/bin/env python3
"""Unit tests for Proxmox RDP status toasts (no VM/SSH required)."""

import importlib.util
import sys
import unittest
from pathlib import Path
from unittest import mock

WINAPPS_DIR = Path(__file__).resolve().parent.parent
if str(WINAPPS_DIR) not in sys.path:
    sys.path.insert(0, str(WINAPPS_DIR))

CLI_PATH = WINAPPS_DIR / "winapps_pve_cli.py"
spec = importlib.util.spec_from_file_location("winapps_pve_cli_test", CLI_PATH)
cli = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cli)


class FakeBackend:
    perm_vmid = 110
    temp_vmid = 111

    def __init__(self, status):
        self.status = status
        self.actions = []

    def configured_ip(self, which="main"):
        return "192.168.1.91"

    def vm_status_raw(self, vmid):
        return self.status

    def qm(self, action, vmid, **kwargs):
        self.actions.append((action, vmid))
        return ""

    def wait_rdp(self, which="main", timeout=180):
        return True


class StatusToastTests(unittest.TestCase):
    def run_launch(self, status):
        backend = FakeBackend(status)
        with mock.patch.object(cli.rdp, "focus_existing_session", return_value=False), \
             mock.patch.object(cli.wb, "rdp_probe", return_value=False), \
             mock.patch.object(cli, "_launch_vm_rdp", return_value=0), \
             mock.patch.object(cli.osd, "show", return_value=True) as show, \
             mock.patch.object(cli.osd, "close", return_value=True) as close, \
             mock.patch.object(cli, "log_info"), \
             mock.patch.object(cli, "log_error"):
            rc = cli.rdp_launch(backend, {"PVE_MAIN_IP": "192.168.1.91"}, "main")
        return rc, backend, show, close

    def test_stopped_vm_shows_starting_toast_until_rdp_launches(self):
        rc, backend, show, close = self.run_launch("stopped")
        self.assertEqual(rc, 0)
        self.assertEqual(backend.actions, [("start", 110)])
        self.assertEqual(show.call_count, 1)
        message = show.call_args.args[0]
        self.assertIn("off", message)
        self.assertIn("starting", message)
        self.assertEqual(show.call_args.kwargs["icon"], "media-play")
        self.assertEqual(close.call_count, 1)

    def test_paused_vm_shows_resuming_toast(self):
        rc, backend, show, close = self.run_launch("paused")
        self.assertEqual(rc, 0)
        self.assertEqual(backend.actions, [("resume", 110)])
        message = show.call_args.args[0]
        self.assertIn("suspended", message)
        self.assertIn("resuming", message)
        self.assertEqual(show.call_args.kwargs["icon"], "media-play")
        self.assertEqual(close.call_count, 1)

    def test_running_vm_without_rdp_shows_waiting_toast(self):
        rc, _backend, show, close = self.run_launch("running")
        self.assertEqual(rc, 0)
        message = show.call_args.args[0]
        self.assertIn("Waiting", message)
        self.assertEqual(show.call_args.kwargs["icon"], "display")
        self.assertEqual(close.call_count, 1)


if __name__ == "__main__":
    unittest.main()
