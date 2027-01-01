#!/usr/bin/env python3
"""Unit tests for the WinApps backend abstraction (no VM/SSH required)."""

import importlib.util
import socket
import tempfile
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


class LocalBackendTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        patcher = mock.patch.object(
            wb, "LOCAL_STATE_FILE", Path(self.tmp.name) / "local-state.json"
        )
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_local_urls_use_container_ips(self):
        backend = wb.LocalBackend({})
        self.assertEqual(backend.web_url("main"), "http://192.168.0.253:8006")
        self.assertEqual(backend.web_url("temp"), "http://192.168.0.254:8006")
        backend = wb.LocalBackend({
            "WINAPPS_MAIN_CONTAINER_IP": "192.168.0.201",
            "WINAPPS_TEMP_CONTAINER_IP": "192.168.0.202",
        })
        self.assertEqual(backend.web_url("main"), "http://192.168.0.201:8006")
        self.assertEqual(backend.web_url("temp"), "http://192.168.0.202:8006")

    def test_local_guest_ip_override_and_neighbor_discovery(self):
        backend = wb.LocalBackend({"WINAPPS_MAIN_GUEST_IP": "192.168.0.173"})
        self.assertEqual(backend.main_ip(), "192.168.0.173")

        backend = wb.LocalBackend({})
        with mock.patch.object(
            backend,
            "_neigh_candidates",
            side_effect=[[], [("192.168.0.173", "REACHABLE")]],
        ), mock.patch.object(backend, "_ping_sweep") as sweep:
            self.assertEqual(backend.main_ip(refresh=True), "192.168.0.173")
            self.assertEqual(sweep.call_count, 1)
            # Cached value is reused without another sweep/neighbor lookup.
            self.assertEqual(backend.main_ip(), "192.168.0.173")
        state = Path(wb.LOCAL_STATE_FILE).read_text()
        self.assertIn("192.168.0.173", state)

    def test_local_sweep_throttle_persists_across_processes(self):
        backend = wb.LocalBackend({})
        with mock.patch.object(
            backend, "_neigh_candidates", return_value=[]
        ), mock.patch.object(backend, "_ping_sweep") as sweep:
            self.assertEqual(backend.main_ip(refresh=True), "")
            self.assertEqual(backend.main_ip(refresh=True), "")
            self.assertEqual(sweep.call_count, 1)
        # A new backend instance (separate CLI process) reads last_sweep
        # from disk and still respects the throttle.
        other = wb.LocalBackend({})
        with mock.patch.object(
            other, "_neigh_candidates", return_value=[]
        ), mock.patch.object(other, "_ping_sweep") as sweep:
            self.assertEqual(other.main_ip(refresh=True), "")
            self.assertEqual(sweep.call_count, 0)

    def test_local_wait_rdp_uses_direct_guest_address(self):
        backend = wb.LocalBackend({"WINAPPS_MAIN_GUEST_IP": "192.168.0.173"})
        calls = []

        def fake_wait(host, port, timeout):
            calls.append((host, port, timeout))
            return True

        with mock.patch.object(wb, "_wait_rdp", side_effect=fake_wait):
            self.assertTrue(backend.wait_rdp("main", timeout=7))
        self.assertEqual(calls, [("192.168.0.173", 3389, 7)])

    def test_local_session_ips_include_container_and_guest(self):
        backend = wb.LocalBackend({})
        with mock.patch.object(
            backend,
            "_docker_status",
            side_effect=lambda name: "running" if name == backend.temp_container else "none",
        ), mock.patch.object(
            backend, "_known_guest_ip", return_value="192.168.0.173"
        ):
            self.assertEqual(
                backend.session_ips(),
                {"192.168.0.254", "192.168.0.173"},
            )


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
