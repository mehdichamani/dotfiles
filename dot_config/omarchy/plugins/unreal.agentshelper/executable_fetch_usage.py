#!/usr/bin/env python3
"""Collect remaining AI-agent quotas for Agents Helper.

Reads the canonical Omarchy usage records written by
`omarchy-agent-usage-update` (~/.local/state/omarchy/agents/usage/*.json) and
refreshes their limits when they are stale. Prints one normalized JSON object
the QML panel can render: every agent that has quota windows, plus supported
agents without a quota window, with the remaining percentage (the records
store the used fraction), reset time and window span so the panel can compare
quota left with time left.
"""
import fcntl
import json
import math
import os
import re
import shutil
import signal
import subprocess
import sys
import time
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

STATE_HOME = Path(os.environ.get("XDG_STATE_HOME") or (Path.home() / ".local" / "state"))
USAGE_DIR = STATE_HOME / "omarchy" / "agents" / "usage"
CACHE_DIR = Path.home() / ".cache" / "omarchy"
LOCK_FILE = CACHE_DIR / "agentshelper.lock"
COPILOT_QUOTA_CACHE = CACHE_DIR / "agentshelper-copilot-quota.json"
COPILOT_QUOTA_URL = "https://api.github.com/copilot_internal/user"
COPILOT_QUOTA_TTL = 120
COPILOT_QUOTA_TIMEOUT = 4.0

REFRESH_AFTER = 120  # seconds before limits are re-fetched
UPDATE_TIMEOUT = 90
MAX_RECORD_BYTES = 512 * 1024
MAX_LIMITS = 12
MAX_TEXT = 120
PRIMARY_AGENTS = ("agy", "codex", "grok", "copilot", "opencode")
NO_LIMIT_AGENTS = {"copilot", "opencode"}


def sanitize(value, limit=MAX_TEXT):
    text = "" if value is None else str(value)
    text = text.replace("<", "").replace(">", "").strip()
    return text[:limit]


def finite_number(value, default=0.0):
    try:
        number = float(value)
    except (TypeError, ValueError):
        return default
    return number if math.isfinite(number) else default


def parse_reset(value):
    if not isinstance(value, str):
        return None
    text = value.strip()
    if not text:
        return None
    try:
        if text.endswith("Z"):
            return datetime.fromisoformat(text[:-1] + "+00:00")
        parsed = datetime.fromisoformat(text)
        return parsed if parsed.tzinfo else parsed.replace(tzinfo=timezone.utc)
    except (TypeError, ValueError):
        return None


def span_from_text(text):
    if not text:
        return 0
    if "context" in text:
        return 0
    if "month" in text or "30-day" in text or "30 day" in text:
        return 30 * 24 * 3600 * 1000
    if "week" in text or "7-day" in text or "seven" in text:
        return 7 * 24 * 3600 * 1000
    match = re.search(r"(\d+)\s*-?\s*h(?:our)?s?\b", text)
    if match:
        return int(match.group(1)) * 3600 * 1000
    match = re.search(r"(\d+)\s*-?\s*min(?:ute)?s?\b", text)
    if match:
        return int(match.group(1)) * 60 * 1000
    if "day" in text or "daily" in text:
        return 24 * 3600 * 1000
    if "five hour" in text or "5 hour" in text or "session" in text or "5-hour" in text:
        return 5 * 3600 * 1000
    return 0


def span_ms_for(entry):
    label = sanitize(entry.get("label") or "", 200).lower()
    title = sanitize(entry.get("title") or "", 200).lower()
    for text in (label, title):
        span = span_from_text(text)
        if span:
            return span
    return 0


def display_title(entry, span):
    title = sanitize(entry.get("title") or "")
    if title:
        return title
    label = sanitize(entry.get("label") or "")
    text = label.lower()
    if span >= 20 * 24 * 3600 * 1000 or "month" in text:
        return "30-day" if "30" in text or span >= 20 * 24 * 3600 * 1000 else "Monthly"
    if "week" in text or span == 7 * 24 * 3600 * 1000:
        return "Weekly"
    if "day" in text:
        return "Daily"
    if "session" in text or span == 5 * 3600 * 1000:
        return "Session"
    if span >= 3600 * 1000:
        hours = span / (3600 * 1000)
        return f"{int(round(hours))}h window"
    if span >= 60 * 1000:
        return f"{int(round(span / 60000))}m window"
    return label or "Limit"


def read_records():
    records = {}
    if not USAGE_DIR.is_dir():
        return records
    try:
        paths = sorted(USAGE_DIR.glob("*.json"))[:60]
    except OSError:
        return records
    for path in paths:
        try:
            if path.stat().st_size > MAX_RECORD_BYTES:
                continue
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        if not isinstance(data, dict):
            continue
        agent_id = sanitize(data.get("id") or path.stem, 40).lower()
        agent_id = re.sub(r"[^a-z0-9_-]", "", agent_id)
        if not agent_id:
            continue
        data["_id"] = agent_id
        records[agent_id] = data
    return records


def tracker_available(agent_id):
    if shutil.which(agent_id):
        return True
    if agent_id == "agy":
        return Path.home().joinpath(".local/share/mise/installs/agy/latest/agy").exists()
    return False


def tracked_ids(records):
    ids = set()
    for agent_id, record in records.items():
        limits = record.get("limits")
        if record.get("ready") is True or (isinstance(limits, list) and len(limits) > 0):
            ids.add(agent_id)
    for agent_id in PRIMARY_AGENTS:
        if agent_id in records or tracker_available(agent_id):
            ids.add(agent_id)
    return sorted(ids)


def registry_account_ids(agent_id):
    path = STATE_HOME / "omarchy" / "agents" / "accounts" / f"{agent_id}.json"
    try:
        if path.stat().st_size > MAX_RECORD_BYTES:
            return None
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict) or not isinstance(data.get("accounts"), list):
        return None
    ids = []
    for account in data["accounts"]:
        if isinstance(account, dict) and isinstance(account.get("id"), str) and account["id"]:
            ids.append(account["id"])
    return ids or None


def needs_refresh(records, ids, now_ms):
    latest = 0
    for agent_id in ids:
        record = records.get(agent_id)
        if not record:
            return True
        fetched = finite_number(record.get("limitsFetchedAt"), 0)
        latest = max(latest, fetched)
        accounts = record.get("accounts")
        if agent_id == "agy":
            registered = registry_account_ids("agy")
            if registered is not None:
                recorded = []
                if isinstance(accounts, list):
                    recorded = [
                        account.get("id")
                        for account in accounts
                        if isinstance(account, dict)
                        and isinstance(account.get("id"), str)
                        and account.get("id")
                    ]
                elif isinstance(record.get("activeAccount"), str) and record.get("activeAccount"):
                    recorded = [record["activeAccount"]]
                if set(registered) != set(recorded):
                    return True
        if not isinstance(accounts, list):
            continue
        for account in accounts:
            if not isinstance(account, dict) or not account.get("limits"):
                continue
            account_fetched = finite_number(account.get("limitsFetchedAt"), finite_number(account.get("fetchedAt"), 0))
            if account_fetched <= 0 or (now_ms - account_fetched) > REFRESH_AFTER * 1000:
                return True
    return latest <= 0 or (now_ms - latest) > REFRESH_AFTER * 1000


def acquire_lock():
    try:
        CACHE_DIR.mkdir(parents=True, exist_ok=True)
        handle = open(LOCK_FILE, "w")
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return handle
    except OSError:
        return None


def kill_group(proc):
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass
    try:
        proc.communicate(timeout=3)
    except Exception:
        pass


def run_update(ids, force):
    custom = Path.home() / ".local" / "state" / "omarchy" / "agent-accounts" / "bin" / "omarchy-agent-usage-update"
    if custom.is_file() and os.access(custom, os.X_OK):
        updater = str(custom)
    else:
        updater = shutil.which("omarchy-agent-usage-update") or "/usr/share/omarchy/bin/omarchy-agent-usage-update"
    if not Path(updater).exists():
        return
    env = os.environ.copy()
    env["OMARCHY_PATH"] = env.get("OMARCHY_PATH") or "/usr/share/omarchy"
    extra = [
        str(Path.home() / ".local" / "share" / "mise" / "shims"),
        str(Path.home() / ".local" / "state" / "omarchy" / "agent-accounts" / "bin"),
        "/usr/share/omarchy/bin",
    ]
    env["PATH"] = os.pathsep.join([env.get("PATH", "")] + [p for p in extra if p not in env.get("PATH", "")])
    cmd = [updater, "--limits-only"]
    if force:
        cmd.append("--force")
    cmd.extend(ids)
    try:
        proc = subprocess.Popen(
            cmd,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            env=env,
            start_new_session=True,
        )
    except OSError:
        return
    try:
        proc.wait(timeout=UPDATE_TIMEOUT)
    except subprocess.TimeoutExpired:
        kill_group(proc)


def github_quota_token():
    for name in ("COPILOT_QUOTA_TOKEN", "GH_TOKEN", "GITHUB_TOKEN"):
        token = os.environ.get(name, "").strip()
        if token:
            return token
    gh = shutil.which("gh")
    if not gh:
        return ""
    try:
        proc = subprocess.run(
            [gh, "auth", "token", "--hostname", "github.com"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=3,
        )
    except (OSError, subprocess.SubprocessError):
        return ""
    return proc.stdout.strip() if proc.returncode == 0 else ""


def nonnegative_number(value):
    number = finite_number(value, -1.0)
    return number if number >= 0 else -1.0


def copilot_snapshot_windows(payload, now):
    if not isinstance(payload, dict):
        return []
    snapshots = payload.get("quota_snapshots")
    if not isinstance(snapshots, dict):
        return []
    snapshot = snapshots.get("chat")
    if not isinstance(snapshot, dict) or snapshot.get("has_quota") is False:
        return []
    entitlement = nonnegative_number(snapshot.get("entitlement"))
    if entitlement <= 0:
        return []
    used = nonnegative_number(snapshot.get("credits_used"))
    if used < 0:
        remaining = nonnegative_number(snapshot.get("remaining"))
        if remaining < 0:
            remaining = nonnegative_number(snapshot.get("quota_remaining"))
        if remaining >= 0:
            used = max(0.0, entitlement - remaining)
    if used < 0:
        percent_remaining = nonnegative_number(snapshot.get("percent_remaining"))
        if percent_remaining >= 0:
            used = entitlement * max(0.0, 100.0 - percent_remaining) / 100.0
    if used < 0:
        return []
    used = min(used, entitlement)
    reset_raw = payload.get("quota_reset_date_utc") or payload.get("quota_reset_date") or ""
    reset_dt = parse_reset(str(reset_raw))
    reset_out = reset_dt.isoformat().replace("+00:00", "Z") if reset_dt is not None and reset_dt > now else ""
    return [{
        "title": "Plan",
        "label": "Monthly",
        "usedPercent": round(used / entitlement * 100.0, 2),
        "remainingPercent": round(max(0.0, 1.0 - used / entitlement) * 100.0, 2),
        "resetAt": reset_out,
        "spanMs": 30 * 24 * 3600 * 1000,
        "usedAmount": round(used, 2),
        "limitAmount": round(entitlement, 2),
        "unit": "AIC",
    }]


def read_copilot_cache():
    try:
        if COPILOT_QUOTA_CACHE.stat().st_size > 64 * 1024:
            return {}
        data = json.loads(COPILOT_QUOTA_CACHE.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def copilot_plan_tier(payload):
    if not isinstance(payload, dict):
        return ""
    sku = str(payload.get("access_type_sku") or "").strip().lower()
    plan = str(payload.get("copilot_plan") or "").strip().lower()
    if "free" in sku or plan == "free":
        return "Free"
    if "business" in sku or plan == "business":
        return "Business"
    if "enterprise" in sku or plan == "enterprise":
        return "Enterprise"
    if "pro" in sku or plan in ("individual_pro", "pro", "pro+"):
        return "Pro"
    return ""


def copilot_quota_windows(now, force=False):
    now_ms = int(now.timestamp() * 1000)
    cached = read_copilot_cache()
    cached_windows = cached.get("windows") if isinstance(cached.get("windows"), list) else []
    cached_tier = str(cached.get("tier") or "")
    cached_at = int(finite_number(cached.get("fetchedAt"), 0))
    if not force and cached_windows and now_ms - cached_at < COPILOT_QUOTA_TTL * 1000:
        return cached_windows, cached_at, cached_tier
    token = github_quota_token()
    if not token:
        return cached_windows, cached_at, cached_tier
    request = urllib.request.Request(
        COPILOT_QUOTA_URL,
        headers={
            "Authorization": f"Bearer {token}",
            "Accept": "application/json",
            "User-Agent": "omarchy-agentshelper",
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=COPILOT_QUOTA_TIMEOUT) as response:
            payload = json.loads(response.read(2_000_000).decode("utf-8"))
    except Exception:
        return cached_windows, cached_at, cached_tier
    windows = copilot_snapshot_windows(payload, now)
    tier = copilot_plan_tier(payload)
    if not windows:
        return cached_windows, cached_at, cached_tier
    try:
        CACHE_DIR.mkdir(parents=True, exist_ok=True)
        tmp = COPILOT_QUOTA_CACHE.with_suffix(".tmp")
        tmp.write_text(json.dumps({"fetchedAt": now_ms, "tier": tier, "windows": windows}), encoding="utf-8")
        tmp.replace(COPILOT_QUOTA_CACHE)
    except OSError:
        pass
    return windows, now_ms, tier


def normalize_windows(raw_limits, now):
    if not isinstance(raw_limits, list):
        raw_limits = []
    windows = []
    for entry in raw_limits[:MAX_LIMITS]:
        if not isinstance(entry, dict):
            continue
        used = finite_number(entry.get("percent"), -1.0)
        if used < 0:
            continue
        used = min(1.0, max(0.0, used))
        reset_raw = entry.get("resetsAt") if isinstance(entry.get("resetsAt"), str) else ""
        reset_dt = parse_reset(reset_raw)
        if reset_dt is not None and reset_dt <= now:
            used = 0.0
            reset_out = ""
        else:
            reset_out = reset_raw.strip() if reset_dt is not None else ""
        span_ms = span_ms_for(entry)
        windows.append({
            "title": display_title(entry, span_ms),
            "label": sanitize(entry.get("label") or ""),
            "usedPercent": round(used * 100.0, 2),
            "remainingPercent": round((1.0 - used) * 100.0, 2),
            "resetAt": reset_out,
            "spanMs": span_ms,
        })
    return windows


def normalize(records, now, force=False):
    now_ms = int(now.timestamp() * 1000)
    agents = []
    for agent_id in sorted(records):
        record = records[agent_id]
        record_name = sanitize(record.get("name") or agent_id, 60)
        account_records = record.get("accounts")
        valid_accounts = [
            a for a in (account_records if isinstance(account_records, list) else [])
            if isinstance(a, dict) and a.get("id")
        ]
        if agent_id == "agy" and len(valid_accounts) >= 2:
            for account in valid_accounts:
                account_id = re.sub(r"[^A-Za-z0-9_-]", "", sanitize(account.get("id") or "", 48))
                if not account_id:
                    continue
                windows = normalize_windows(account.get("limits"), now)
                limits_fetched = max(
                    0.0,
                    finite_number(account.get("limitsFetchedAt"), finite_number(account.get("fetchedAt"), 0)),
                )
                stale = account.get("limitsStale") is True or account.get("stale") is True
                if limits_fetched > 0 and now_ms - limits_fetched > 30 * 60 * 1000:
                    stale = True
                agents.append({
                    "id": f"{agent_id}:{account_id}",
                    "agentId": agent_id,
                    "accountId": account_id,
                    "accountLabel": sanitize(account.get("label") or account_id, 40),
                    "active": account.get("active") is True,
                    "primary": account.get("primary") is True,
                    "name": record_name,
                    "tier": "",
                    "account": sanitize(account.get("email") or account.get("accountName") or "", 64),
                    "note": sanitize(account.get("usageStatusText") or account.get("authHelpText") or "", 160),
                    "stale": stale,
                    "fetchedAt": int(limits_fetched),
                    "todayPrompts": int(max(0, finite_number(account.get("todayPrompts"), 0))),
                    "todayTokens": int(max(0, finite_number(account.get("todayTotalTokens"), 0))),
                    "windows": windows,
                })
            continue

        windows = normalize_windows(record.get("limits"), now)
        extra_fetched = 0
        extra_tier = ""
        if agent_id == "copilot":
            extra_windows, extra_fetched, extra_tier = copilot_quota_windows(now, force)
            if not windows and extra_windows:
                windows = extra_windows
        if not windows:
            if agent_id not in NO_LIMIT_AGENTS:
                continue
            if (
                record.get("ready") is not True
                and finite_number(record.get("todayPrompts"), 0) <= 0
                and finite_number(record.get("todayTotalTokens"), 0) <= 0
            ):
                continue
        limits_fetched = max(finite_number(record.get("limitsFetchedAt"), 0), extra_fetched)
        stale = record.get("limitsStale") is True
        if limits_fetched > 0 and now_ms - limits_fetched > 30 * 60 * 1000:
            stale = True
        tier = sanitize(record.get("tierLabel") or "", 24)
        if agent_id == "copilot":
            tier = sanitize(extra_tier, 24)
        elif agent_id == "agy":
            tier = ""
        agents.append({
            "id": agent_id,
            "agentId": agent_id,
            "accountId": "",
            "accountLabel": "",
            "active": False,
            "primary": False,
            "name": record_name,
            "tier": tier,
            "account": sanitize(record.get("accountName") or "", 64),
            "note": sanitize(record.get("usageStatusText") or record.get("authHelpText") or "", 160),
            "stale": stale,
            "fetchedAt": int(limits_fetched),
            "todayPrompts": int(max(0, finite_number(record.get("todayPrompts"), 0))),
            "todayTokens": int(max(0, finite_number(record.get("todayTotalTokens"), 0))),
            "windows": windows,
        })
    return {"ok": True, "timestamp": int(now.timestamp()), "updated": time.strftime("%H:%M"), "agents": agents}


def main():
    force = "--force" in sys.argv
    now = datetime.now(timezone.utc)
    records = read_records()
    ids = tracked_ids(records)
    if force or needs_refresh(records, ids, int(now.timestamp() * 1000)):
        lock = acquire_lock()
        if lock is not None:
            try:
                run_update(ids, force)
            finally:
                lock.close()
                try:
                    LOCK_FILE.unlink()
                except OSError:
                    pass
            records = read_records()
    print(json.dumps(normalize(records, datetime.now(timezone.utc), force)))


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:  # noqa: BLE001 - always hand QML a JSON answer
        print(json.dumps({"ok": False, "error": str(exc)[:200], "agents": []}))
