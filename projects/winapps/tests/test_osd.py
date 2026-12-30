#!/usr/bin/env python3
"""Unit tests for WinApps status toasts (no shell UI required)."""

import importlib.util
import unittest
from pathlib import Path
from types import SimpleNamespace

OSD_PATH = Path(__file__).resolve().parent.parent / "winapps_osd.py"
spec = importlib.util.spec_from_file_location("winapps_osd", OSD_PATH)
osd = importlib.util.module_from_spec(spec)
spec.loader.exec_module(osd)


class RecordingRun:
    def __init__(self, returncode=0):
        self.calls = []
        self.returncode = returncode

    def __call__(self, cmd, **kwargs):
        self.calls.append((cmd, kwargs))
        return SimpleNamespace(returncode=self.returncode)


class ShowTests(unittest.TestCase):
    def test_prefers_omarchy_osd_with_icon_and_duration(self):
        run = RecordingRun()
        which = lambda name: "/usr/bin/omarchy-osd" if name == "omarchy-osd" else None
        ok = osd.show(
            "Windows VM is off — starting...",
            icon="media-play",
            duration=60000,
            env={},
            which_fn=which,
            run_fn=run,
        )
        self.assertTrue(ok)
        self.assertEqual(
            run.calls[0][0],
            [
                "/usr/bin/omarchy-osd",
                "-i",
                "media-play",
                "-m",
                "Windows VM is off — starting...",
                "-d",
                "60000",
            ],
        )

    def test_falls_back_to_notify_send(self):
        run = RecordingRun()
        which = lambda name: "/usr/bin/notify-send" if name == "notify-send" else None
        ok = osd.show("Resuming...", env={}, which_fn=which, run_fn=run)
        self.assertTrue(ok)
        self.assertEqual(run.calls[0][0][:4], ["/usr/bin/notify-send", "-a", "WinApps", "-t"])
        self.assertIn("Resuming...", run.calls[0][0])

    def test_can_be_disabled_and_ignores_blank_messages(self):
        run = RecordingRun()
        which = lambda name: "/usr/bin/omarchy-osd" if name == "omarchy-osd" else None
        self.assertFalse(osd.show("Starting...", env={"WINAPPS_OSD": "0"}, which_fn=which, run_fn=run))
        self.assertFalse(osd.show("   ", env={}, which_fn=which, run_fn=run))
        self.assertEqual(run.calls, [])

    def test_missing_commands_and_failures_are_safe(self):
        run = RecordingRun(returncode=1)
        self.assertFalse(osd.show("Starting...", env={}, which_fn=lambda name: None, run_fn=run))
        self.assertFalse(
            osd.show("Starting...", env={}, which_fn=lambda name: "/usr/bin/omarchy-osd", run_fn=run)
        )

    def test_close_uses_osd_ipc(self):
        run = RecordingRun()
        which = lambda name: "/usr/bin/omarchy-shell" if name == "omarchy-shell" else None
        self.assertTrue(osd.close(env={}, which_fn=which, run_fn=run))
        self.assertEqual(run.calls[0][0], ["/usr/bin/omarchy-shell", "-q", "osd", "close"])


if __name__ == "__main__":
    unittest.main()
