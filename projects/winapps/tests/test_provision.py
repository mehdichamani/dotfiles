#!/usr/bin/env python3
"""Unit tests for Proxmox VM provisioning (no SSH/Proxmox required)."""

import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

WINAPPS_DIR = Path(__file__).resolve().parent.parent
if str(WINAPPS_DIR) not in sys.path:
    sys.path.insert(0, str(WINAPPS_DIR))

CLI_PATH = WINAPPS_DIR / "winapps_pve_cli.py"
spec = importlib.util.spec_from_file_location("winapps_pve_cli_prov_test", CLI_PATH)
cli = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cli)


class FakeBackend:
    ssh_host = "proxmox"
    ssh_port = "22"
    perm_vmid = 110
    temp_vmid = 111

    def __init__(self, template_vmid=9000):
        self.template_vmid = template_vmid
        self.vms = set()
        self.templates = set()
        self.qm_calls = []
        self.ssh_response = ""
        self.stopped = []
        self.state_template = None

    def reachable(self):
        return True

    def vm_exists(self, vmid):
        return int(vmid) in self.vms

    def vm_is_template(self, vmid):
        return int(vmid) in self.templates

    def vm_status_raw(self, vmid):
        return "running" if int(vmid) in self.vms else "none"

    def qm(self, *args, **kwargs):
        self.qm_calls.append(args)
        action = args[0]
        if action == "create":
            self.vms.add(int(args[1]))
        elif action == "clone":
            self.vms.add(int(args[2]))
        elif action == "template":
            self.templates.add(int(args[1]))
        return ""

    def ssh(self, command, **kwargs):
        return self.ssh_response

    def _net0_mac(self, vmid):
        return "aa:bb:cc:dd:ee:ff"

    def _stop_vm(self, vmid, timeout=120):
        self.stopped.append(int(vmid))

    def _wait_stopped(self, vmid, timeout):
        return True

    def _set_template_vmid(self, vmid, captured_at=None):
        self.state_template = int(vmid)


class CreateGoldenVmTests(unittest.TestCase):
    def test_create_golden_vm_uses_expected_hardware_and_isos(self):
        backend = FakeBackend()
        cli._create_golden_vm(backend, {}, 9000, "tiny11.iso", "winapps-answer.iso")
        self.assertEqual(backend.qm_calls[0][0:2], ("create", 9000))
        create = backend.qm_calls[0]
        self.assertIn("local:iso/tiny11.iso,media=cdrom", create)
        self.assertIn("local:iso/winapps-answer.iso,media=cdrom", create)
        self.assertIn("order=ide2;sata0", create)
        self.assertEqual(backend.qm_calls[1][:2], ("start", 9000))


class FirstlogonTests(unittest.TestCase):
    def test_detects_done_in_guest_exec_output(self):
        backend = FakeBackend()
        backend.ssh_response = json.dumps({
            "exitcode": 0,
            "out-data": "[PS] DONE\r\n",
        })
        self.assertTrue(cli._firstlogon_done(backend, 9000))

    def test_rejects_missing_or_not_done(self):
        backend = FakeBackend()
        backend.ssh_response = json.dumps({"exitcode": 1, "out-data": ""})
        self.assertFalse(cli._firstlogon_done(backend, 9000))
        backend.ssh_response = "not json"
        self.assertFalse(cli._firstlogon_done(backend, 9000))
        backend.ssh_response = ""
        self.assertFalse(cli._firstlogon_done(backend, 9000))


class IsoPrepareTests(unittest.TestCase):
    def test_uploads_only_missing_isos(self):
        with tempfile.TemporaryDirectory() as tmp:
            windows_iso = Path(tmp) / "tiny11.iso"
            windows_iso.write_text("")
            env = {"WINAPPS_ISO_PATH": str(windows_iso)}
            backend = FakeBackend()
            with mock.patch.object(cli, "_remote_file_exists", side_effect=lambda _b, p: p.endswith("winapps-answer.iso")), \
                 mock.patch.object(cli, "_upload_to_proxmox") as upload:
                windows, answer = cli._ensure_golden_isos(backend, env)
            self.assertEqual(windows, "tiny11.iso")
            self.assertEqual(answer, "winapps-answer.iso")
            upload.assert_called_once()
            args = upload.call_args.args
            self.assertEqual(Path(args[1]), windows_iso)
            self.assertTrue(args[2].endswith("/tiny11.iso"))


class ProvisionFlowTests(unittest.TestCase):
    def test_existing_template_is_reused_without_changes(self):
        backend = FakeBackend()
        backend.vms.add(9000)
        backend.templates.add(9000)
        with mock.patch.object(cli, "log_info"), mock.patch.object(cli, "log_ok"):
            template_vmid, ready = cli._provision_golden(backend, {})
        self.assertEqual(template_vmid, 9000)
        self.assertTrue(ready)
        self.assertEqual(backend.qm_calls, [])

    def test_no_wait_creates_and_starts_without_cloning_permanent(self):
        backend = FakeBackend()
        env = {"WINAPPS_MAIN_IP": "192.168.1.91"}
        with mock.patch.object(cli, "_ensure_golden_isos", return_value=("tiny.iso", "winapps-answer.iso")), \
             mock.patch.object(cli, "log_info"), mock.patch.object(cli, "log_ok"):
            rc = cli.cmd_create_vms(backend, env, ["--no-wait"])
        self.assertEqual(rc, 0)
        self.assertEqual([c[0] for c in backend.qm_calls], ["create", "start"])
        self.assertNotIn(110, backend.vms)

    def test_wait_finalizes_golden_and_clones_permanent(self):
        backend = FakeBackend()
        backend.vms.add(9000)
        env = {"PVE_MAIN_IP": "192.168.1.91"}
        with mock.patch.object(cli, "_wait_for_firstlogon", return_value=True), \
             mock.patch.object(cli, "log_info"), mock.patch.object(cli, "log_ok"):
            rc = cli.cmd_create_vms(backend, env, ["--timeout", "30"])
        self.assertEqual(rc, 0)
        actions = [c[0] for c in backend.qm_calls]
        self.assertEqual(actions, ["set", "template", "clone"])
        self.assertIn(9000, backend.templates)
        self.assertIn(110, backend.vms)
        self.assertEqual(backend.state_template, 9000)

    def test_skip_golden_requires_existing_template(self):
        backend = FakeBackend()
        with mock.patch.object(cli, "log_error") as error:
            rc = cli.cmd_create_vms(backend, {}, ["--skip-golden"])
        self.assertEqual(rc, 1)
        self.assertTrue(error.called)
        self.assertEqual(backend.qm_calls, [])

    def test_existing_permanent_vm_is_not_recloned(self):
        backend = FakeBackend()
        backend.vms.update({9000, 110})
        backend.templates.add(9000)
        with mock.patch.object(cli, "log_info"), mock.patch.object(cli, "log_ok"):
            rc = cli.cmd_create_vms(backend, {}, [])
        self.assertEqual(rc, 0)
        self.assertEqual(backend.qm_calls, [])

    def test_dry_run_does_not_mutate_vms(self):
        backend = FakeBackend()
        with mock.patch.object(cli, "log_info"):
            rc = cli.cmd_create_vms(backend, {}, ["--dry-run"])
        self.assertEqual(rc, 0)
        self.assertEqual(backend.qm_calls, [])


class CliArgumentTests(unittest.TestCase):
    def test_invalid_timeout_rejected(self):
        backend = FakeBackend()
        with mock.patch.object(cli, "log_error"):
            self.assertEqual(cli.cmd_create_vms(backend, {}, ["--timeout", "nope"]), 2)


if __name__ == "__main__":
    unittest.main()
