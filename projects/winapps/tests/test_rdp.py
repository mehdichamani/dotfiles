#!/usr/bin/env python3
"""Unit tests for the WinApps RDP launcher (no Remmina/FreeRDP processes)."""

import importlib.util
import os
import stat
import tempfile
import unittest
from pathlib import Path
from unittest import mock

RDP_PATH = Path(__file__).resolve().parent.parent / "winapps_rdp.py"
spec = importlib.util.spec_from_file_location("winapps_rdp", RDP_PATH)
rdp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rdp)


class RenderProfileTests(unittest.TestCase):
    def test_render_replaces_placeholders_and_has_required_settings(self):
        text = rdp.render_profile("WinApps", "127.0.0.1:3390", "unreal")
        self.assertIn("name=WinApps\n", text)
        self.assertIn("server=127.0.0.1:3390\n", text)
        self.assertIn("username=unreal\n", text)
        self.assertIn("password=.\n", text)
        self.assertIn("quality=9\n", text)
        self.assertIn("network=lan\n", text)
        self.assertIn("colordepth=99\n", text)
        self.assertIn("glyph-cache=1\n", text)
        self.assertIn("keyboard_grab=1\n", text)
        self.assertIn("viewmode=4\n", text)
        self.assertNotIn("{{", text)

    def test_format_server(self):
        self.assertEqual(rdp.format_server("127.0.0.1", 3389), "127.0.0.1")
        self.assertEqual(rdp.format_server("127.0.0.1", 3390), "127.0.0.1:3390")
        self.assertEqual(rdp.format_server("192.168.1.91", 3389), "192.168.1.91")


class WriteProfileTests(unittest.TestCase):
    def test_profiles_are_private_and_updated(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp) / "remmina"
            home = Path(tmp) / "home"
            programs = Path(tmp) / "Programs"
            home.mkdir()
            programs.mkdir()
            env = {"HOME": str(home), "WINAPPS_PROGRAMS_DIR": str(programs)}
            main = rdp.write_profile(
                "main", "192.168.1.91", 3389, "unreal", env=env, profile_dir_path=directory
            )
            temp = rdp.write_profile(
                "temp", "127.0.0.1", 3390, "other", env=env, profile_dir_path=directory
            )
            self.assertEqual(main.name, "winapps-main.remmina")
            self.assertEqual(temp.name, "winapps-temp.remmina")
            self.assertIn("name=WinApps\n", main.read_text())
            self.assertIn("server=192.168.1.91\n", main.read_text())
            self.assertIn("username=unreal\n", main.read_text())
            self.assertIn("name=WinAppsTemp\n", temp.read_text())
            self.assertIn("server=127.0.0.1:3390\n", temp.read_text())
            self.assertIn("username=other\n", temp.read_text())
            self.assertEqual(stat.S_IMODE(os.stat(main).st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(os.stat(temp).st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(os.stat(directory).st_mode), 0o700)

            # Rewriting the same VM replaces the old host (e.g. new temp VM IP).
            rdp.write_profile(
                "temp", "192.168.1.55", 3389, "other", env=env,
                profile_dir_path=directory,
            )
            self.assertIn("server=192.168.1.55\n", temp.read_text())
            self.assertNotIn("127.0.0.1:3390", temp.read_text())

    def test_drive_redirection_skips_missing_folders(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp) / "remmina"
            home = Path(tmp) / "home"
            home.mkdir()
            missing_programs = Path(tmp) / "missing-programs"
            env = {"HOME": str(home), "WINAPPS_PROGRAMS_DIR": str(missing_programs)}
            main = rdp.write_profile(
                "main", "192.168.1.91", 3389, "unreal", env=env,
                profile_dir_path=directory,
            )
            text = main.read_text()
            self.assertIn(f"drive=Home,{home.resolve()}\n", text)
            self.assertNotIn("Programs,", text)

            # The temp shared folder is created locally; an unavailable
            # external Programs folder is skipped without breaking the launch.
            temp = rdp.write_profile(
                "temp", "127.0.0.1", 3390, "other", env=env,
                profile_dir_path=directory,
            )
            temp_shared = home / "WinAppsTemp-Shared"
            self.assertTrue(temp_shared.is_dir())
            self.assertIn(
                f"drive=WinAppsTempShared,{temp_shared.resolve()}\n",
                temp.read_text(),
            )
            self.assertNotIn("Programs,", temp.read_text())

    def test_render_replaces_drive_placeholder(self):
        text = rdp.render_profile(
            "WinApps", "192.168.1.91", "unreal", drive="Home,/home/unreal;Programs,/mnt/p"
        )
        self.assertIn("drive=Home,/home/unreal;Programs,/mnt/p\n", text)
        self.assertNotIn("{{", text)


class RemminaPrefTests(unittest.TestCase):
    def test_creates_missing_pref(self):
        with tempfile.TemporaryDirectory() as tmp:
            pref = Path(tmp) / "remmina.pref"
            rdp.ensure_remmina_quality_pref(pref_file=pref)
            self.assertEqual(pref.read_text(), "[remmina_pref]\nrdp_quality_9=180\n")

    def test_inserts_into_existing_section(self):
        with tempfile.TemporaryDirectory() as tmp:
            pref = Path(tmp) / "remmina.pref"
            pref.write_text("[remmina_pref]\nhostkey=65508\n")
            rdp.ensure_remmina_quality_pref(pref_file=pref)
            self.assertEqual(
                pref.read_text(),
                "[remmina_pref]\nrdp_quality_9=180\nhostkey=65508\n",
            )

    def test_replaces_existing_quality_value_and_is_idempotent(self):
        with tempfile.TemporaryDirectory() as tmp:
            pref = Path(tmp) / "remmina.pref"
            pref.write_text(
                "[remmina_pref]\nrdp_quality_9=80\nsave_view_mode=true\n"
            )
            rdp.ensure_remmina_quality_pref(pref_file=pref)
            content = pref.read_text()
            self.assertIn("rdp_quality_9=180\n", content)
            self.assertIn("save_view_mode=true\n", content)
            self.assertNotIn("rdp_quality_9=80", content)

            rdp.ensure_remmina_quality_pref(pref_file=pref)
            self.assertEqual(pref.read_text(), content)


class ClientSelectionTests(unittest.TestCase):
    @staticmethod
    def which_map(mapping):
        return lambda name: mapping.get(name)

    def test_auto_prefers_remmina(self):
        which = self.which_map({"remmina": "/usr/bin/remmina", "xfreerdp3": "/usr/bin/xfreerdp3"})
        self.assertEqual(rdp.choose_client({}, None, which_fn=which), "remmina")

    def test_auto_falls_back_to_freerdp(self):
        which = self.which_map({"xfreerdp": "/usr/bin/xfreerdp"})
        self.assertEqual(rdp.choose_client({}, None, which_fn=which), "freerdp")

    def test_explicit_choice_and_missing_client(self):
        which = self.which_map({"remmina": "/usr/bin/remmina"})
        self.assertEqual(rdp.choose_client({"WINAPPS_RDP_CLIENT": "freerdp"}, None, which_fn=which), None)
        self.assertEqual(rdp.choose_client({"WINAPPS_RDP_CLIENT": "remmina"}, None, which_fn=which), "remmina")
        self.assertEqual(rdp.choose_client({"WINAPPS_RDP_CLIENT": "auto"}, None, which_fn=self.which_map({})), None)


class FocusExistingTests(unittest.TestCase):
    def write_profile(self, directory, which="main", host="192.168.1.91", port=3389):
        home = Path(directory).parent / "home"
        home.mkdir(exist_ok=True)
        return rdp.write_profile(
            which, host, port, "unreal",
            env={"HOME": str(home)},
            profile_dir_path=directory,
        )

    def write_proc(self, root, pid, lines, inodes):
        fd_dir = Path(root) / str(pid) / "fd"
        fd_dir.mkdir(parents=True)
        for index, inode in enumerate(inodes):
            (fd_dir / str(index)).symlink_to(f"socket:[{inode}]")
        net_dir = Path(root) / str(pid) / "net"
        net_dir.mkdir()
        header = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n"
        (net_dir / "tcp").write_text(header + "\n".join(lines) + "\n")
        (net_dir / "tcp6").write_text(header)

    @staticmethod
    def client(
        title="WinApps",
        pid=4321,
        address="0xabc",
        klass="org.remmina.Remmina",
        mapped=True,
        hidden=False,
        focus_history=0,
    ):
        return {
            "address": address,
            "class": klass,
            "title": title,
            "pid": pid,
            "mapped": mapped,
            "hidden": hidden,
            "focusHistoryID": focus_history,
        }

    def test_parse_and_read_profile_server(self):
        self.assertEqual(rdp.parse_server("127.0.0.1:3390"), ("127.0.0.1", 3390))
        self.assertEqual(rdp.parse_server("192.168.1.91"), ("192.168.1.91", 3389))
        self.assertEqual(rdp.parse_server("[::1]:3390"), ("::1", 3390))
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp) / "profiles"
            self.write_profile(directory, "temp", "127.0.0.1", 3390)
            self.assertEqual(
                rdp.read_profile_server("temp", env={}, profile_dir_path=directory),
                ("127.0.0.1", 3390),
            )
            self.assertIsNone(
                rdp.read_profile_server("main", env={}, profile_dir_path=directory)
            )

    def test_find_remmina_window_matches_only_exact_vm_title(self):
        clients = [
            self.client(title="Remmina Remote Desktop Client", pid=1, address="0x1"),
            self.client(title="WinApps", pid=2, address="0x2", hidden=True),
            self.client(title="WinAppsTemp", pid=3, address="0x3"),
            self.client(title="WinApps", pid=4, address="0x4", focus_history=5),
            self.client(title="WinApps", pid=5, address="0x5", focus_history=1),
        ]
        self.assertEqual(
            rdp.find_remmina_window("main", clients), {"address": "0x5", "pid": 5}
        )
        self.assertEqual(
            rdp.find_remmina_window("temp", clients), {"address": "0x3", "pid": 3}
        )

    def test_established_connection_must_belong_to_remmina_pid_and_target(self):
        # 192.168.1.91:3389, owned by pid 4321, socket inode 777.
        tcp_line = (
            "   0: 0A01A8C0:9C40 5B01A8C0:0D3D 01 00000000:00000000 "
            "00:00000000 00000000 1000 0 777 1"
        )
        closed_line = (
            "   1: 0A01A8C0:9C41 5B01A8C0:0D3D 0A 00000000:00000000 "
            "00:00000000 00000000 1000 0 778 1"
        )
        with tempfile.TemporaryDirectory() as tmp:
            proc = Path(tmp) / "proc"
            self.write_proc(proc, 4321, [tcp_line, closed_line], [777])
            # Same socket table (same network namespace) but a different
            # process owns different socket inodes.
            self.write_proc(proc, 8888, [tcp_line, closed_line], [999])
            self.assertTrue(
                rdp.has_established_connection(4321, "192.168.1.91", 3389, proc_dir=proc)
            )
            self.assertFalse(
                rdp.has_established_connection(4321, "192.168.1.92", 3389, proc_dir=proc)
            )
            self.assertFalse(
                rdp.has_established_connection(4321, "192.168.1.91", 3390, proc_dir=proc)
            )
            self.assertFalse(
                rdp.has_established_connection(9998, "192.168.1.91", 3389, proc_dir=proc)
            )
            self.assertFalse(
                rdp.has_established_connection(8888, "192.168.1.91", 3389, proc_dir=proc)
            )

    def test_focuses_connected_window_and_skips_when_disconnected(self):
        tcp_line = (
            "   0: 0A01A8C0:9C40 5B01A8C0:0D3D 01 00000000:00000000 "
            "00:00000000 00000000 1000 0 777 1"
        )
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp) / "profiles"
            self.write_profile(directory, "main", "192.168.1.91", 3389)
            proc = Path(tmp) / "proc"
            self.write_proc(proc, 4321, [tcp_line], [777])
            clients = [self.client(pid=4321, address="0xabc")]
            which = lambda name: "/usr/bin/hyprctl" if name == "hyprctl" else None

            with mock.patch.object(rdp, "_get_hyprctl_clients", return_value=clients), \
                 mock.patch.object(rdp, "_focus_hyprland_address", return_value=True) as focus:
                focused = rdp.focus_existing_session(
                    "main",
                    env={},
                    profile_dir_path=directory,
                    proc_dir=proc,
                    which_fn=which,
                )
            self.assertTrue(focused)
            focus.assert_called_once_with("/usr/bin/hyprctl", "0xabc")

            # Window exists, but its process has no established target socket.
            with mock.patch.object(rdp, "_get_hyprctl_clients", return_value=[self.client(pid=9998)]), \
                 mock.patch.object(rdp, "_focus_hyprland_address", return_value=True) as focus:
                focused = rdp.focus_existing_session(
                    "main",
                    env={},
                    profile_dir_path=directory,
                    proc_dir=proc,
                    which_fn=which,
                )
            self.assertFalse(focused)
            focus.assert_not_called()

    def test_focus_does_not_cross_match_temp_and_main(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp) / "profiles"
            self.write_profile(directory, "main", "192.168.1.91", 3389)
            client = self.client(title="WinAppsTemp", pid=4321, address="0xabc")
            with mock.patch.object(rdp, "_get_hyprctl_clients", return_value=[client]), \
                 mock.patch.object(rdp, "_focus_hyprland_address", return_value=True) as focus:
                focused = rdp.focus_existing_session(
                    "main",
                    env={},
                    profile_dir_path=directory,
                    proc_dir=Path(tmp) / "proc",
                    which_fn=lambda name: "/usr/bin/hyprctl",
                )
            self.assertFalse(focused)
            focus.assert_not_called()

    def test_focus_requires_hyprctl_and_handles_dispatch_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp) / "profiles"
            self.write_profile(directory, "main", "192.168.1.91", 3389)
            with mock.patch.object(rdp, "_get_hyprctl_clients") as get_clients:
                focused = rdp.focus_existing_session(
                    "main",
                    env={},
                    profile_dir_path=directory,
                    which_fn=lambda name: None,
                )
            self.assertFalse(focused)
            get_clients.assert_not_called()

        with mock.patch.object(rdp.subprocess, "run") as run:
            # New Lua dispatcher works on Hyprland 0.57+.
            run.return_value = mock.Mock(returncode=0, stdout="ok", stderr="")
            self.assertTrue(rdp._focus_hyprland_address("/usr/bin/hyprctl", "0xabc"))
            first_command = run.call_args[0][0]
            self.assertIn("hl.dsp.focus(", first_command[2])
            self.assertIn('"address:0xabc"', first_command[2])

            # If the new form fails, fall back to the old string dispatcher.
            run.reset_mock()
            run.side_effect = [
                mock.Mock(returncode=7, stdout="", stderr="invalid"),
                mock.Mock(returncode=0, stdout="ok", stderr=""),
            ]
            self.assertTrue(rdp._focus_hyprland_address("/usr/bin/hyprctl", "0xabc"))
            self.assertEqual(run.call_count, 2)
            self.assertIn("focuswindow", run.call_args_list[1][0][0])

            # Both forms fail.
            run.reset_mock()
            run.side_effect = None
            run.return_value = mock.Mock(returncode=0, stdout="No such window", stderr="")
            self.assertFalse(rdp._focus_hyprland_address("/usr/bin/hyprctl", "0xabc"))

    def test_focus_cli_exit_codes(self):
        with mock.patch.object(rdp.wb, "load_env", return_value={}), \
             mock.patch.object(rdp, "focus_existing_session", return_value=True):
            self.assertEqual(rdp.main(["--which", "main", "--focus-existing"]), 0)
        with mock.patch.object(rdp.wb, "load_env", return_value={}), \
             mock.patch.object(rdp, "focus_existing_session", return_value=False):
            self.assertEqual(rdp.main(["--which", "main", "--focus-existing"]), 1)


class SharedDriveTests(unittest.TestCase):
    def test_existing_folders_are_selected_per_profile(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp) / "home"
            programs = Path(tmp) / "Programs"
            home.mkdir()
            programs.mkdir()
            env = {"HOME": str(home), "WINAPPS_PROGRAMS_DIR": str(programs)}
            self.assertEqual(
                rdp.remmina_drive_value("main", env),
                f"Home,{home.resolve()};Programs,{programs.resolve()}",
            )
            temp_shared = home / "WinAppsTemp-Shared"
            temp_shared.mkdir()
            self.assertEqual(
                rdp.remmina_drive_value("temp", env),
                f"WinAppsTempShared,{temp_shared.resolve()};Programs,{programs.resolve()}",
            )

    def test_freerdp_gets_drive_arguments(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp) / "home"
            home.mkdir()
            env = {"HOME": str(home), "WINAPPS_PROGRAMS_DIR": str(Path(tmp) / "missing")}
            proc = mock.Mock(pid=123)
            with mock.patch.object(
                rdp.shutil, "which",
                side_effect=lambda name: "/usr/bin/xfreerdp3" if name == "xfreerdp3" else None,
            ), mock.patch.object(rdp.wb, "run", return_value=(0, "", "")), \
                 mock.patch.object(rdp.subprocess, "Popen", return_value=proc) as popen:
                rc, pid = rdp.launch_freerdp(
                    "main", "192.168.1.91", 3389, "unreal", "pw",
                    Path(tmp) / "xfreerdp.log", env=env,
                )
            self.assertEqual((rc, pid), (0, 123))
            args = popen.call_args[0][0]
            self.assertIn(f"/drive:Home,{home.resolve()}", args)
            self.assertFalse(any(arg.startswith("/drive:Programs,") for arg in args))


class PasswordStorageTests(unittest.TestCase):
    def test_skips_store_when_keyring_password_matches(self):
        with tempfile.TemporaryDirectory() as tmp:
            profile = Path(tmp) / "winapps-main.remmina"
            profile.write_text("")
            calls = []

            def fake_run(cmd, **kwargs):
                calls.append(cmd)
                return mock.Mock(returncode=0, stdout="pw\n", stderr="")

            with mock.patch.object(rdp.shutil, "which", side_effect=lambda name: "/usr/bin/secret-tool" if name == "secret-tool" else None), \
                 mock.patch.object(rdp.subprocess, "run", side_effect=fake_run):
                method = rdp.store_remmina_password(profile, "pw", "WinApps")
            self.assertEqual(method, "secret-tool")
            self.assertEqual(len(calls), 1)
            self.assertEqual(calls[0][1], "lookup")

    def test_stores_when_lookup_mismatches(self):
        with tempfile.TemporaryDirectory() as tmp:
            profile = Path(tmp) / "winapps-main.remmina"
            profile.write_text("")
            calls = []

            def fake_run(cmd, **kwargs):
                calls.append(cmd)
                if cmd[1] == "lookup":
                    return mock.Mock(returncode=0, stdout="old-pw\n", stderr="")
                return mock.Mock(returncode=0, stdout="", stderr="")

            with mock.patch.object(rdp.shutil, "which", side_effect=lambda name: "/usr/bin/secret-tool" if name == "secret-tool" else None), \
                 mock.patch.object(rdp.subprocess, "run", side_effect=fake_run):
                method = rdp.store_remmina_password(profile, "new-pw", "WinApps")
            self.assertEqual(method, "secret-tool")
            self.assertEqual([c[1] for c in calls], ["lookup", "store"])
            self.assertEqual(calls[1][-6:], [
                "xdg:schema", "org.remmina.Password", "filename", str(profile.resolve()),
                "key", "password",
            ])


class LaunchTests(unittest.TestCase):
    def test_remmina_launch_renders_profile_and_stores_password(self):
        messages = {"info": [], "warn": [], "error": []}
        with tempfile.TemporaryDirectory() as tmp:
            profile = Path(tmp) / "winapps-main.remmina"
            with mock.patch.object(rdp, "choose_client", return_value="remmina"), \
                 mock.patch.object(rdp, "ensure_remmina_quality_pref") as pref, \
                 mock.patch.object(rdp, "write_profile", return_value=profile) as write, \
                 mock.patch.object(rdp, "store_remmina_password", return_value="secret-tool") as store, \
                 mock.patch.object(rdp, "launch_remmina", return_value=(0, 4321)) as launch:
                rc = rdp.launch_rdp(
                    "main", "192.168.1.91", 3389, "unreal", "pw",
                    env={}, profile_dir_path=tmp,
                    info=messages["info"].append,
                    warn=messages["warn"].append,
                    error=messages["error"].append,
                )
            self.assertEqual(rc, 0)
            self.assertEqual(pref.call_count, 1)
            write.assert_called_once_with(
                "main", "192.168.1.91", 3389, "unreal", env={}, profile_dir_path=tmp
            )
            store.assert_called_once_with(profile, "pw", "WinApps")
            self.assertEqual(launch.call_args[0][0], profile)
            self.assertTrue(messages["info"])

    def test_falls_back_to_freerdp_when_password_storage_fails(self):
        messages = {"info": [], "warn": [], "error": []}
        with tempfile.TemporaryDirectory() as tmp:
            profile = Path(tmp) / "winapps-main.remmina"
            with mock.patch.object(rdp, "choose_client", return_value="remmina"), \
                 mock.patch.object(rdp, "ensure_remmina_quality_pref"), \
                 mock.patch.object(rdp, "write_profile", return_value=profile), \
                 mock.patch.object(rdp, "store_remmina_password", return_value=None), \
                 mock.patch.object(rdp.shutil, "which", side_effect=lambda name: "/usr/bin/xfreerdp3" if name == "xfreerdp3" else None), \
                 mock.patch.object(rdp, "launch_freerdp", return_value=(0, 99)) as launch:
                rc = rdp.launch_rdp(
                    "main", "192.168.1.91", 3389, "unreal", "pw",
                    env={},
                    info=messages["info"].append,
                    warn=messages["warn"].append,
                    error=messages["error"].append,
                )
            self.assertEqual(rc, 0)
            self.assertEqual(launch.call_count, 1)
            self.assertTrue(messages["warn"])

    def test_no_client_returns_error(self):
        messages = {"info": [], "warn": [], "error": []}
        with mock.patch.object(rdp, "choose_client", return_value=None):
            rc = rdp.launch_rdp(
                "temp", "127.0.0.1", 3390, "unreal", "pw",
                env={"WINAPPS_RDP_CLIENT": "auto"},
                info=messages["info"].append,
                warn=messages["warn"].append,
                error=messages["error"].append,
            )
        self.assertEqual(rc, 1)
        self.assertTrue(messages["error"])


if __name__ == "__main__":
    unittest.main()
