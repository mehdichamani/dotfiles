#!/usr/bin/env python3
"""Unit tests for the first-run configuration wizard (no VM required)."""

import importlib.util
import tempfile
import unittest
from pathlib import Path

CONFIG_PATH = Path(__file__).resolve().parent.parent / "winapps_config.py"
spec = importlib.util.spec_from_file_location("winapps_config", CONFIG_PATH)
cfg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cfg)


class UpdateEnvTests(unittest.TestCase):
    def test_updates_keys_and_preserves_secrets_and_comments(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = Path(tmp) / ".env"
            env.write_text(
                "# machine local\n"
                "USERNAME=keep-user\n"
                "PASSWORD=keep-secret\n"
                "WINAPPS_BACKEND=local\n"
                "OTHER=stay\n"
            )
            env.chmod(0o644)
            cfg.update_env_file(
                env,
                {
                    "WINAPPS_BACKEND": "proxmox",
                    "PVE_MAIN_IP": "192.168.1.91",
                    "PVE_PERM_VMID": "110",
                },
            )
            text = env.read_text()
            self.assertIn("# machine local\n", text)
            self.assertIn("USERNAME=keep-user\n", text)
            self.assertIn("PASSWORD=keep-secret\n", text)
            self.assertIn("OTHER=stay\n", text)
            self.assertIn("WINAPPS_BACKEND=proxmox\n", text)
            self.assertIn("PVE_MAIN_IP=192.168.1.91\n", text)
            self.assertIn("PVE_PERM_VMID=110\n", text)
            self.assertEqual(text.count("WINAPPS_BACKEND="), 1)
            self.assertEqual(env.stat().st_mode & 0o777, 0o600)


class BackendSelectionTests(unittest.TestCase):
    def test_normalizes_aliases(self):
        self.assertEqual(cfg.normalize_backend("1"), "local")
        self.assertEqual(cfg.normalize_backend("docker"), "local")
        self.assertEqual(cfg.normalize_backend("2"), "proxmox")
        self.assertEqual(cfg.normalize_backend("pve"), "proxmox")
        self.assertIsNone(cfg.normalize_backend("nope"))


class WizardTests(unittest.TestCase):
    def test_proxmox_wizard_writes_fixed_targets_and_file_paths(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            env = tmp_path / ".env"
            windows_iso = tmp_path / "tiny11.iso"
            virtio_iso = tmp_path / "virtio-win.iso"
            openssh_zip = tmp_path / "OpenSSH-Win64.zip"
            for path in (windows_iso, virtio_iso, openssh_zip):
                path.write_text("")
            answers = iter(
                [
                    "2",                  # backend: Proxmox
                    "",                   # SSH host default
                    "",                   # SSH port default
                    "",                   # main VM ID default
                    "192.168.1.91",       # fixed main IP
                    "",                   # temp VM ID default
                    "",                   # temp IP optional
                    "",                   # template IDs default
                    str(windows_iso),     # Windows install ISO
                    str(virtio_iso),      # VirtIO ISO
                    str(openssh_zip),     # OpenSSH zip
                    "unreal",             # Windows username
                ]
            )
            prompts = []
            code = cfg.run_init(
                env_path=env,
                input_fn=lambda prompt: (prompts.append(prompt), next(answers))[1],
                output_fn=lambda _msg: None,
                temp_env_path=tmp_path / "temp.env",
            )
            self.assertEqual(code, 0)
            data = cfg.read_env_file(env)
            self.assertEqual(data["WINAPPS_BACKEND"], "proxmox")
            self.assertEqual(data["PVE_SSH_HOST"], "proxmox")
            self.assertEqual(data["PVE_SSH_PORT"], "22")
            self.assertEqual(data["PVE_PERM_VMID"], "110")
            self.assertEqual(data["PVE_MAIN_IP"], "192.168.1.91")
            self.assertEqual(data["PVE_TEMP_VMID"], "111")
            self.assertEqual(data["PVE_TEMP_IP"], "")
            self.assertEqual(data["PVE_TEMPLATE_IDS"], "9000,9001")
            self.assertEqual(data["WINAPPS_ISO_PATH"], str(windows_iso))
            self.assertEqual(data["WINAPPS_VIRTIO_ISO"], str(virtio_iso))
            self.assertEqual(data["WINAPPS_OPENSSH_ZIP"], str(openssh_zip))
            self.assertEqual(data["WINAPPS_USERNAME"], "unreal")
            self.assertNotIn("WINAPPS_TEMP_ISO_PATH", data)
            self.assertNotIn("WINAPPS_PROGRAMS_DIR", data)
            self.assertTrue(any("fixed IP" in prompt for prompt in prompts))
            self.assertTrue(any("VirtIO" in prompt for prompt in prompts))
            self.assertTrue(any("OpenSSH" in prompt for prompt in prompts))

    def test_proxmox_wizard_rejects_missing_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            env = tmp_path / ".env"
            answers = iter(
                [
                    "2",
                    "",
                    "",
                    "",
                    "192.168.1.91",
                    "",
                    "",
                    "",
                    "missing.iso",
                    "missing.iso",
                    "missing.iso",
                ]
            )
            errors = []
            with self.assertRaises(cfg.PromptError):
                cfg.run_init(
                    env_path=env,
                    input_fn=lambda _prompt: next(answers),
                    output_fn=errors.append,
                    temp_env_path=tmp_path / "temp.env",
                )
            self.assertTrue(any("File not found" in message for message in errors))
            self.assertFalse(env.exists())

    def test_docker_wizard_keeps_local_paths(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            iso = tmp_path / "main.iso"
            temp_iso = tmp_path / "temp.iso"
            programs = tmp_path / "Programs"
            iso.write_text("")
            temp_iso.write_text("")
            programs.mkdir()
            env = tmp_path / ".env"
            answers = iter(
                [
                    "1",              # backend: Docker
                    str(iso),         # main ISO
                    str(temp_iso),    # temp ISO
                    str(programs),    # programs dir
                    "eno1",           # LAN parent interface
                    "192.168.0.0/24", # LAN subnet
                    "192.168.0.1",    # LAN gateway
                    "192.168.0.252/30",  # Docker static IP range
                    "unreal",         # Windows username
                ]
            )
            code = cfg.run_init(
                env_path=env,
                input_fn=lambda _prompt: next(answers),
                output_fn=lambda _msg: None,
                temp_env_path=tmp_path / "temp.env",
            )
            self.assertEqual(code, 0)
            data = cfg.read_env_file(env)
            self.assertEqual(data["WINAPPS_BACKEND"], "local")
            self.assertEqual(data["WINAPPS_ISO_PATH"], str(iso))
            self.assertEqual(data["WINAPPS_TEMP_ISO_PATH"], str(temp_iso))
            self.assertEqual(data["WINAPPS_PROGRAMS_DIR"], str(programs))
            self.assertEqual(data["WINAPPS_LAN_NETWORK"], "winapps-lan")
            self.assertEqual(data["WINAPPS_LAN_PARENT"], "eno1")
            self.assertEqual(data["WINAPPS_LAN_SUBNET"], "192.168.0.0/24")
            self.assertEqual(data["WINAPPS_LAN_GATEWAY"], "192.168.0.1")
            self.assertEqual(data["WINAPPS_LAN_IP_RANGE"], "192.168.0.252/30")
            self.assertEqual(data["WINAPPS_MAIN_CONTAINER_IP"], "192.168.0.253")
            self.assertEqual(data["WINAPPS_TEMP_CONTAINER_IP"], "192.168.0.254")
            self.assertEqual(data["WINAPPS_MAIN_MAC"], "02:AA:BB:CC:DD:01")
            self.assertEqual(data["WINAPPS_TEMP_MAC"], "02:AA:BB:CC:DD:02")


if __name__ == "__main__":
    unittest.main()
