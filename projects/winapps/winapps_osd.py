#!/usr/bin/env python3
"""Transient on-screen status messages ("toasts") for WinApps.

On Omarchy this uses the bottom-center Quickshell OSD (the same overlay as
"Launching ...") through ``omarchy-osd``. On other desktops it falls back to a
short ``notify-send`` notification. Set ``WINAPPS_OSD=0`` to disable it.
"""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys

DEFAULT_DURATION_MS = 8000
_DISABLED_VALUES = ("0", "false", "off", "no")


def _disabled(env=None) -> bool:
    environment = os.environ if env is None else env
    return (environment.get("WINAPPS_OSD") or "").strip().lower() in _DISABLED_VALUES


def _run(cmd, run_fn=subprocess.run) -> bool:
    try:
        result = run_fn(
            cmd,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=3,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return False
    return result.returncode == 0


def show(
    message: str,
    icon: str = "",
    duration: int = DEFAULT_DURATION_MS,
    title: str = "WinApps",
    *,
    env=None,
    which_fn=shutil.which,
    run_fn=subprocess.run,
) -> bool:
    """Show a short status message; return True when it was dispatched."""
    text = " ".join(str(message or "").split())
    if not text or _disabled(env):
        return False
    try:
        duration_ms = max(0, int(duration))
    except (TypeError, ValueError):
        duration_ms = DEFAULT_DURATION_MS

    osd = which_fn("omarchy-osd")
    if osd:
        cmd = [osd]
        if icon:
            cmd.extend(["-i", str(icon)])
        cmd.extend(["-m", text, "-d", str(duration_ms)])
        return _run(cmd, run_fn=run_fn)

    notify = which_fn("notify-send")
    if notify:
        timeout_ms = duration_ms if duration_ms > 0 else 5000
        cmd = [notify, "-a", title, "-t", str(timeout_ms), text]
        return _run(cmd, run_fn=run_fn)
    return False


def close(*, env=None, which_fn=shutil.which, run_fn=subprocess.run) -> bool:
    """Dismiss an active Omarchy OSD, if one is open."""
    if _disabled(env):
        return False
    shell = which_fn("omarchy-shell")
    if not shell:
        return False
    return _run([shell, "-q", "osd", "close"], run_fn=run_fn)


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="Show or close a WinApps status toast.")
    sub = parser.add_subparsers(dest="command", required=True)

    show_parser = sub.add_parser("show", help="show a transient status message")
    show_parser.add_argument("--message", "-m", required=True)
    show_parser.add_argument("--icon", "-i", default="")
    show_parser.add_argument("--duration", "-d", type=int, default=DEFAULT_DURATION_MS)
    show_parser.add_argument("--title", default="WinApps")

    sub.add_parser("close", help="dismiss an active Omarchy OSD")

    args = parser.parse_args(argv)
    if args.command == "show":
        return 0 if show(args.message, icon=args.icon, duration=args.duration, title=args.title) else 1
    return 0 if close() else 1


if __name__ == "__main__":
    sys.exit(main())
