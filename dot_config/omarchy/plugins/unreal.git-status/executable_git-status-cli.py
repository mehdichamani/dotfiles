#!/usr/bin/env python3
"""Terminal (CLI) view of the git-status collector.

Reads the same config as the Omarchy widget, or checks directories passed on
the command line. On a phone (Termux) it can also pull the collector result
from another machine over SSH:

    git-status                        # local config sources
    git-status --only-problems        # only repos needing attention
    git-status --json                 # raw collector JSON
    git-status ~/projects ~/src       # inspect arbitrary directories
    git-status --remote home-tailscale
"""

import argparse
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

HOME = Path.home()
DEFAULT_COLLECTOR = HOME / ".config/omarchy/plugins/unreal.git-status/git-status-collector.py"
REMOTE_COLLECTOR = "~/.config/omarchy/plugins/unreal.git-status/git-status-collector.py"

RESET = "\033[0m"
BOLD = "\033[1m"
DIM = "\033[2m"
RED = "\033[31m"
GREEN = "\033[32m"
YELLOW = "\033[33m"


def c(code, text, enabled):
    return f"{code}{text}{RESET}" if enabled else text


def find_collector():
    env_path = os.environ.get("GIT_STATUS_COLLECTOR")
    candidates = []
    if env_path:
        candidates.append(Path(env_path).expanduser())
    candidates.append(DEFAULT_COLLECTOR)
    for path in candidates:
        if path.is_file():
            return path
    return None


def load_collector_output(collector, config_path=None):
    env = os.environ.copy()
    if config_path:
        env["GIT_STATUS_CONFIG"] = str(config_path)
    res = subprocess.run(
        [sys.executable or "python3", str(collector)],
        capture_output=True,
        text=True,
        env=env,
    )
    if res.returncode != 0:
        raise RuntimeError(res.stderr.strip() or f"collector exited with {res.returncode}")
    try:
        return json.loads(res.stdout)
    except Exception as e:
        raise RuntimeError(f"collector returned invalid JSON: {e}")


def load_remote_output(host):
    remote_cmd = os.environ.get("GIT_STATUS_REMOTE_CMD") or f"python3 {REMOTE_COLLECTOR}"
    res = subprocess.run(
        ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", host, remote_cmd],
        capture_output=True,
        text=True,
    )
    if res.returncode != 0:
        raise RuntimeError(res.stderr.strip() or f"ssh {host} exited with {res.returncode}")
    try:
        return json.loads(res.stdout)
    except Exception as e:
        raise RuntimeError(f"remote collector returned invalid JSON: {e}")


def make_paths_config(paths):
    sources = []
    for raw in paths:
        p = os.path.abspath(os.path.expanduser(raw))
        if not os.path.isdir(p):
            raise RuntimeError(f"Not a directory: {raw}")
        if os.path.exists(os.path.join(p, ".git")):
            sources.append({"path": p, "mode": "repo"})
        else:
            sources.append({"path": p, "mode": "scan", "maxDepth": 1})
    fd, name = tempfile.mkstemp(prefix="git-status-", suffix=".json")
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump({"sources": sources, "ignoreDirs": [".git", "node_modules", ".venv", "venv"]}, f)
    return Path(name)


def needs_attention(r):
    return bool(
        r.get("isDirty")
        or r.get("hasSync")
        or r.get("isError")
        or r.get("isNoGit")
        or r.get("isNoBackup")
        or r.get("unpushed", 0) > 0
    )


def status_icon(r):
    if r.get("isNoGit"):
        return "⊘"
    if r.get("isError") or r.get("isNoBackup"):
        return "⚠"
    if r.get("isDirty"):
        return "●"
    if r.get("hasSync"):
        return "↕"
    return "✓"


def details_text(r):
    if r.get("isError"):
        return r.get("error") or "Git error"
    parts = []
    if r.get("noRemote"):
        parts.append("No remote")
    elif r.get("noUpstream"):
        parts.append("No upstream")
    if r.get("unpushed", 0) > 0 and not r.get("noRemote"):
        parts.append(f"{r['unpushed']} unpushed")
    if r.get("ahead", 0) > 0:
        parts.append(f"↑{r['ahead']}")
    if r.get("behind", 0) > 0:
        parts.append(f"↓{r['behind']}")
    if r.get("staged", 0) > 0:
        parts.append(f"+{r['staged']} staged")
    if r.get("unstaged", 0) > 0:
        parts.append(f"*{r['unstaged']} modified")
    if r.get("untracked", 0) > 0:
        parts.append(f"?{r['untracked']} untracked")
    if not parts:
        return "Up to date & clean"
    return " · ".join(parts)


def short(text, limit):
    text = str(text or "")
    if len(text) <= limit:
        return text
    return text[: max(limit - 1, 1)] + "…"


def print_report(data, only_problems=False, color=False):
    if data.get("error"):
        print(c(RED, f"git-status: {data['error']}", color), file=sys.stderr)
        return 1

    repos = data.get("repos") or []
    total = data.get("totalCount", len(repos))
    attention = data.get("attentionCount", 0)

    if attention == 0:
        summary = f"All {total} repositories backed up and clean"
        print(c(BOLD + GREEN, "Git Repositories · " + summary, color))
    else:
        parts = []
        if data.get("noRemoteCount", 0):
            parts.append(f"{data['noRemoteCount']} no remote")
        if data.get("noUpstreamCount", 0):
            parts.append(f"{data['noUpstreamCount']} no upstream")
        if data.get("unpushedCount", 0):
            parts.append(f"{data['unpushedCount']} unpushed")
        if data.get("dirtyCount", 0):
            parts.append(f"{data['dirtyCount']} dirty")
        if data.get("syncCount", 0):
            parts.append(f"{data['syncCount']} sync pending")
        if data.get("errorCount", 0):
            parts.append(f"{data['errorCount']} error")
        summary = f"{attention} need attention"
        if parts:
            summary += " (" + ", ".join(parts) + ")"
        summary += f" · {total} total"
        print(c(BOLD + RED, "Git Repositories · " + summary, color))

    shown = [r for r in repos if (not only_problems or needs_attention(r))]
    if not shown:
        if only_problems:
            print(c(DIM, "No repositories need attention.", color))
        else:
            print(c(DIM, "No repositories found.", color))
        return 0

    name_width = min(max((len(short(r.get("name", ""), 26)) for r in shown), default=4), 26)
    branch_width = min(
        max((len(short(r.get("branch", ""), 16)) for r in shown if not r.get("isNoGit")), default=0),
        16,
    )

    for r in shown:
        icon = status_icon(r)
        details = details_text(r)
        if r.get("isNoGit") or r.get("isError") or r.get("isNoBackup"):
            icon_color = RED
            details_color = RED
        elif r.get("isDirty") or r.get("hasSync") or r.get("unpushed", 0) > 0:
            icon_color = YELLOW
            details_color = YELLOW if (r.get("isDirty") or r.get("hasSync")) else DIM
        else:
            icon_color = GREEN
            details_color = DIM

        name = short(r.get("name", ""), 26)
        line = f" {c(icon_color, icon, color)} {name:<{name_width}}"
        if branch_width and not r.get("isNoGit"):
            branch = short(r.get("branch", ""), 16)
            line += f"  {c(DIM, f'[{branch}]'.ljust(branch_width + 2), color)}"
        line += "  " + c(details_color, details, color)
        print(line)
    return 0


def main():
    parser = argparse.ArgumentParser(
        prog="git-status",
        description="Show Git repository status (same data as the Omarchy git-status widget).",
    )
    parser.add_argument("paths", nargs="*", help="directories to inspect instead of the config sources")
    parser.add_argument("--json", action="store_true", help="print raw collector JSON")
    parser.add_argument("-p", "--only-problems", action="store_true", help="show only repositories needing attention")
    parser.add_argument("--no-color", action="store_true", help="disable ANSI colors")
    parser.add_argument("-r", "--remote", metavar="HOST", help="run the collector on a remote host over SSH")
    args = parser.parse_args()

    if args.remote and args.paths:
        parser.error("--remote cannot be combined with directory paths")

    color = (
        (not args.no_color)
        and (not args.json)
        and bool(os.environ.get("TERM")) and os.environ.get("TERM") != "dumb"
        and sys.stdout.isatty()
    )

    temp_config = None
    try:
        if args.remote:
            data = load_remote_output(args.remote)
        else:
            collector = find_collector()
            if not collector:
                print(
                    "git-status: collector not found (expected ~/.config/omarchy/plugins/unreal.git-status/git-status-collector.py)",
                    file=sys.stderr,
                )
                return 2
            if args.paths:
                temp_config = make_paths_config(args.paths)
                data = load_collector_output(collector, temp_config)
            else:
                data = load_collector_output(collector)
    except RuntimeError as e:
        print(f"git-status: {e}", file=sys.stderr)
        if "config not found" in str(e).lower():
            print("hint: pass directories (git-status ~/projects), or use --remote HOST from Termux.", file=sys.stderr)
        return 2
    finally:
        if temp_config:
            try:
                temp_config.unlink()
            except OSError:
                pass

    if args.json:
        print(json.dumps(data, ensure_ascii=False))
        return 0
    return print_report(data, only_problems=args.only_problems, color=color)


if __name__ == "__main__":
    sys.exit(main())
