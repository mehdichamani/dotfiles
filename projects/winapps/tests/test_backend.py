#!/usr/bin/env python3
"""Unit tests for the WinApps backend abstraction (no VM/SSH required)."""

import importlib.util
import unittest
from pathlib import Path

BACKEND_PATH = Path(__file__).resolve().parent.parent / "winapps_backend.py"
spec = importlib.util.spec_from_file_location("winapps_backend", BACKEND_PATH)
wb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wb)


class ProxmoxParsingTests(unittest.TestCase):
    def test_parse_and_map_status(self):
        self.assertEqual(wb.ProxmoxBackend._parse_status("status: running"), "running")
        self.assertEqual(wb.ProxmoxBackend._parse_status("status: stopped"), "stopped")
        self.assertEqual(
            wb.ProxmoxBackend._parse_status("Configuration file does not exist"),
            "none",
        )
        self.assertEqual(wb.ProxmoxBackend._map_status("stopped"), "exited")
        self.assertEqual(wb.ProxmoxBackend._map_status("paused"), "paused")
        self.assertEqual(wb.ProxmoxBackend._map_status("running"), "running")

    def test_net0_mac_from_config(self):
        cfg = "name: winapps\nnet0: e1000=BC:24:11:B1:F3:6B,bridge=vmbr0\n"
        self.assertEqual(wb.ProxmoxBackend._net0_mac_from_cfg(cfg), "bc:24:11:b1:f3:6b")
        self.assertEqual(wb.ProxmoxBackend._net0_mac_from_cfg("name: x"), "")

    def test_golden_from_template_config(self):
        cfg = "template: 1\nmeta: creation-qemu=11.1,ctime=1700000000,uid=x\n"
        golden = wb.ProxmoxBackend._golden_from_cfg(cfg, 9000, {"captured_at": 0})
        self.assertTrue(golden["present"])
        self.assertEqual(golden["captured_at"], 1700000000)
        self.assertEqual(golden["iso"], "pve:9000")
        golden2 = wb.ProxmoxBackend._golden_from_cfg(cfg, 9001, {"captured_at": 1800000000})
        self.assertEqual(golden2["captured_at"], 1800000000)
        missing = wb.ProxmoxBackend._golden_from_cfg("name: winapps", 9000, {})
        self.assertFalse(missing["present"])

    def test_backend_selection(self):
        self.assertIsInstance(wb.get_backend({"WINAPPS_BACKEND": "proxmox"}), wb.ProxmoxBackend)
        self.assertIsInstance(wb.get_backend({}), wb.LocalBackend)


if __name__ == "__main__":
    unittest.main()
