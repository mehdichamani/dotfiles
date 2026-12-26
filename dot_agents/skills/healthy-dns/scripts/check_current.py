#!/usr/bin/env python3
"""Compatibility shim: the Android current-state fingerprint moved to
android/check_current.py (see ../references/android.md). This shim only
forwards, so old invocations keep working."""
import os, runpy, sys

if __name__ == "__main__":
    target = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                          "android", "check_current.py")
    sys.argv[0] = target
    runpy.run_path(target, run_name="__main__")
