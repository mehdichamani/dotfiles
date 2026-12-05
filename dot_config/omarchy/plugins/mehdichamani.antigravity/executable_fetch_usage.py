#!/usr/bin/env python3
import fcntl
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import urlparse

CACHE_FILE = Path.home() / ".cache" / "omarchy" / "antigravity_gemini.json"
CACHE_FILE.parent.mkdir(parents=True, exist_ok=True)
LOCK_FILE = CACHE_FILE.with_name("antigravity_usage.lock")
CACHE_TTL = 120  # seconds; the poller runs every 45s, so this skips most runs

def proxy_is_up(url):
    try:
        parsed = urlparse(url)
        host = parsed.hostname or "127.0.0.1"
        port = parsed.port or 8080
        with socket.create_connection((host, port), timeout=0.4):
            return True
    except OSError:
        return False

def get_proxy_env():
    env = os.environ.copy()
    proxy_state = Path.home() / ".config" / "proxy_state"
    target_proxy = ""
    if proxy_state.exists():
        try:
            target_proxy = proxy_state.read_text(encoding="utf-8").strip()
        except Exception:
            pass

    if not target_proxy:
        target_proxy = "http://127.0.0.1:10808"

    # Only inject the proxy when it is actually reachable. The old code always
    # forced localhost:10808, which broke every quota fetch whenever that
    # proxy was down (VPN/TUN setups route fine without it).
    if not proxy_is_up(target_proxy):
        return env

    env["http_proxy"] = target_proxy
    env["https_proxy"] = target_proxy
    env["HTTP_PROXY"] = target_proxy
    env["HTTPS_PROXY"] = target_proxy
    env["all_proxy"] = target_proxy
    env["ALL_PROXY"] = target_proxy
    env["no_proxy"] = "localhost,127.0.0.1,::1,localaddress,.local,192.168.0.0/16,10.0.0.0/8,172.16.0.0/12"
    env["NO_PROXY"] = env["no_proxy"]
    return env

def read_cache():
    if not CACHE_FILE.exists():
        return None
    try:
        data = json.loads(CACHE_FILE.read_text(encoding="utf-8"))
        if time.time() - data.get("timestamp", 0) < CACHE_TTL:
            return data
    except Exception:
        pass
    return None

def read_cache_any():
    """Return the last cache entry regardless of age (used when a fetch is busy)."""
    try:
        return json.loads(CACHE_FILE.read_text(encoding="utf-8"))
    except Exception:
        return None

def acquire_lock():
    """Try to become the only running fetcher.

    A single agy call can take ~10s; without this guard, slow runs overlap and
    leave several agy/mise process trees alive at once. Returns an open file
    handle that must stay alive for the duration of the run, or None if another
    fetch is already in progress.
    """
    try:
        handle = open(LOCK_FILE, "w")
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return handle
    except OSError:
        return None

def kill_group(proc):
    """Kill the whole process group of a timed-out fetch.

    timeout= only kills the direct child (bash/mise); its grandchildren used to
    survive, get reparented to systemd, and keep holding mise's lockfiles.
    """
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass
    try:
        proc.communicate(timeout=5)
    except Exception:
        pass

def run_agy(cmd, env, timeout=25):
    """Run agy in its own session and reap its whole group on timeout."""
    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=env,
        start_new_session=True,
    )
    try:
        out, err = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        kill_group(proc)
        raise
    return out, err

def parse_reset_dt(reset_str):
    if not reset_str:
        return None
    s = reset_str.strip()
    try:
        if s.endswith("Z"):
            return datetime.fromisoformat(s[:-1] + "+00:00")
        elif "+" in s or "-" in s:
            try:
                return datetime.fromisoformat(s)
            except Exception:
                return datetime.strptime(s, "%Y-%m-%d %H:%M %z")
    except Exception:
        pass
    return None

def calc_time_percent(reset_str, total_seconds):
    dt = parse_reset_dt(reset_str)
    if not dt:
        return 0.0
    now = datetime.now(timezone.utc)
    diff = (dt - now).total_seconds()
    if diff <= 0:
        return 0.0
    return round(min(100.0, max(0.0, (diff / total_seconds) * 100)), 1)

def format_relative_reset(reset_str):
    dt = parse_reset_dt(reset_str)
    if not dt:
        return reset_str or ""

    now = datetime.now(timezone.utc)
    diff = dt - now
    total_seconds = int(diff.total_seconds())

    if total_seconds <= 0:
        return "now"

    days = total_seconds // 86400
    hours = (total_seconds % 86400) // 3600
    minutes = (total_seconds % 3600) // 60

    if days > 1:
        return f"{days} days"
    elif days == 1:
        return "1 day"
    elif hours > 1:
        return f"{hours} hours"
    elif hours == 1:
        return "1 hour"
    elif minutes > 1:
        return f"{minutes} minutes"
    elif minutes == 1:
        return "1 minute"
    else:
        return "less than a minute"

def fetch_usage():
    agy_bin = shutil.which("agy")
    if not agy_bin:
        return {"ok": False, "error": "agy not found on PATH (is mise installed?)", "timestamp": time.time()}
    cmd = [agy_bin, "-p", "/usage"]

    env = get_proxy_env()

    try:
        output, stderr = run_agy(cmd, env)
    except subprocess.TimeoutExpired:
        return {"ok": False, "error": "agy timed out", "timestamp": time.time()}
    except Exception as e:
        return {"ok": False, "error": str(e), "timestamp": time.time()}

    # Parse Gemini lines
    # e.g.:
    # Gemini Models          Weekly Limit Remaining     22%   2026-10-24 08:03 +0330
    # Gemini Models          Five Hour Limit Remaining  98%   2026-10-23 20:23 +0330
    five_hour_pct = None
    five_hour_reset = ""
    weekly_pct = None
    weekly_reset = ""

    for line in output.splitlines():
        line = line.strip()
        if "Gemini Models" not in line:
            continue
        m_5h = re.search(r"Five Hour Limit Remaining\s+(\d+)%\s+(.+)", line)
        if m_5h:
            five_hour_pct = int(m_5h.group(1))
            five_hour_reset = m_5h.group(2).strip()

        m_wk = re.search(r"Weekly Limit Remaining\s+(\d+)%\s+(.+)", line)
        if m_wk:
            weekly_pct = int(m_wk.group(1))
            weekly_reset = m_wk.group(2).strip()

    if five_hour_pct is None and weekly_pct is None:
        err_msg = stderr.strip() or "No Gemini quota found in output"
        return {"ok": False, "error": err_msg, "raw": output, "timestamp": time.time()}

    min_pct = min(
        [p for p in (five_hour_pct, weekly_pct) if p is not None],
        default=0
    )

    five_hour_time_pct = calc_time_percent(five_hour_reset, 5 * 3600)
    weekly_time_pct = calc_time_percent(weekly_reset, 7 * 24 * 3600)

    data = {
        "ok": True,
        "five_hour_percent": five_hour_pct if five_hour_pct is not None else 0,
        "five_hour_time_percent": five_hour_time_pct,
        "five_hour_reset": five_hour_reset,
        "five_hour_reset_rel": format_relative_reset(five_hour_reset),
        "weekly_percent": weekly_pct if weekly_pct is not None else 0,
        "weekly_time_percent": weekly_time_pct,
        "weekly_reset": weekly_reset,
        "weekly_reset_rel": format_relative_reset(weekly_reset),
        "min_percent": min_pct,
        "timestamp": time.time(),
        "time_str": time.strftime("%H:%M:%S")
    }

    try:
        CACHE_FILE.write_text(json.dumps(data), encoding="utf-8")
    except Exception:
        pass

    return data

def main():
    force = "--force" in sys.argv
    lock = acquire_lock()
    if lock is None:
        cached = read_cache_any()
        if cached:
            print(json.dumps(cached))
        else:
            print(json.dumps({"ok": False, "error": "usage fetch already running", "timestamp": time.time()}))
        return

    if not force:
        cached = read_cache()
        if cached:
            print(json.dumps(cached))
            return

    res = fetch_usage()
    print(json.dumps(res))

if __name__ == "__main__":
    main()
