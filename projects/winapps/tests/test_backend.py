#!/usr/bin/env python3
"""Unit tests for the WinApps backend abstraction (no VM/SSH required)."""

import importlib.util
import socket
import threading
import unittest
from pathlib import Path
from unittest import mock

BACKEND_PATH = Path(__file__).resolve().parent.parent / "winapps_backend.py"
spec = importlib.util.spec_from_file_location("winapps_backend", BACKEND_PATH)
wb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wb)


class RdpProbeTests(unittest.TestCase):
    def test_probe_accepts_rdp_header(self):
        server = socket.socket()
        server.bind(("127.0.0.1", 0))
        server.listen(1)
        port = server.getsockname()[1]

        def serve():
            conn, _ = server.accept()
            conn.recv(1024)
            conn.sendall(b"\x03\x00\x00\x13")
            conn.close()
            server.close()

        thread = threading.Thread(target=serve, daemon=True)
        thread.start()
        self.assertTrue(wb.rdp_probe("127.0.0.1", port, timeout=1))
        thread.join(timeout=1)

    def test_probe_rejects_closed_port(self):
        sock = socket.socket()
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
        sock.close()
        self.assertFalse(wb.rdp_probe("127.0.0.1", port, timeout=0.2))


class ConfiguredTargetTests(unittest.TestCase):
    def test_wait_rdp_uses_fixed_ip_without_discovery(self):
        backend = wb.ProxmoxBackend({"PVE_MAIN_IP": "192.168.1.91"})
        calls = []

        def fake_wait(host, port, timeout):
            calls.append((host, port, timeout))
            return True

        with mock.patch.object(wb, "_wait_rdp", side_effect=fake_wait), \
             mock.patch.object(backend, "_discover_ip", side_effect=AssertionError("discovery used")):
            self.assertTrue(backend.wait_rdp("main", timeout=7))
            self.assertEqual(backend.main_ip(refresh=True), "192.168.1.91")
        self.assertEqual(calls, [("192.168.1.91", 3389, 7)])

    def test_empty_fixed_ip_keeps_discovery(self):
        backend = wb.ProxmoxBackend({})
        self.assertEqual(backend.configured_ip("main"), "")
        self.assertEqual(backend.configured_ip("temp"), "")

    def test_template_vmid_uses_first_configured_template_id(self):
        backend = wb.ProxmoxBackend({"PVE_TEMPLATE_IDS": "9100,9101"})
        with mock.patch.object(backend, "_load_state", return_value={}):
            self.assertEqual(backend.template_vmid, 9100)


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
