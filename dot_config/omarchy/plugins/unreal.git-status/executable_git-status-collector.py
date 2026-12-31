#!/usr/bin/env python3
import os
import sys
import json
import subprocess
from concurrent.futures import ThreadPoolExecutor

def get_configured_repos():
    repos = []
    nongit_repos = []
    # 1. Config file if exists (~/.config/omarchy/git-repos.json)
    config_file = os.path.expanduser("~/.config/omarchy/git-repos.json")
    if os.path.isfile(config_file):
        try:
            with open(config_file, "r", encoding="utf-8") as f:
                data = json.load(f)
                if isinstance(data, list):
                    for r in data:
                        p = os.path.expanduser(r) if isinstance(r, str) else os.path.expanduser(r.get("path", ""))
                        if p and os.path.isdir(p) and p not in repos:
                            repos.append(p)
        except Exception:
            pass

    # 2. Defaults if empty or complementary
    chezmoi_path = os.path.expanduser("~/.local/share/chezmoi")
    if os.path.isdir(os.path.join(chezmoi_path, ".git")) and chezmoi_path not in repos:
        repos.append(chezmoi_path)

    projects_dir = os.path.expanduser("~/projects")
    if os.path.isdir(projects_dir):
        ignored_dirs = {".git", "node_modules", ".venv", "venv", "__pycache__", "target", "build", "dist", ".cache"}
        try:
            # Top-level project folders without a .git dir are flagged as needing attention
            for entry in sorted(os.listdir(projects_dir)):
                if entry in ignored_dirs or entry.startswith("."):
                    continue
                p = os.path.join(projects_dir, entry)
                if os.path.isdir(p) and not os.path.isdir(os.path.join(p, ".git")):
                    nongit_repos.append(p)
            for root, dirs, _ in os.walk(projects_dir):
                # Calculate depth relative to projects_dir (depth 0 is projects_dir itself)
                rel_path = os.path.relpath(root, projects_dir)
                depth = 0 if rel_path == "." else len(rel_path.split(os.sep))
                
                # Check if current directory is a git repo
                if depth > 0 and os.path.isdir(os.path.join(root, ".git")) and root not in repos:
                    repos.append(root)

                # Stop descending deeper than max depth 2
                if depth >= 2:
                    dirs.clear()
                    continue

                # Prune unwanted directories
                dirs[:] = [d for d in dirs if d not in ignored_dirs and not d.startswith(".")]
        except Exception:
            pass

    return repos, nongit_repos

def inspect_repo(repo_path, no_git=False):
    p = os.path.expanduser(repo_path)
    name = os.path.basename(p)
    if no_git or not os.path.isdir(os.path.join(p, ".git")):
        return {
            "name": name,
            "path": p,
            "branch": "",
            "error": "No git repository",
            "isError": True,
            "isNoGit": True,
            "isDirty": False,
            "hasSync": False,
            "isClean": False,
            "ahead": 0,
            "behind": 0,
            "staged": 0,
            "unstaged": 0,
            "untracked": 0
        }

    try:
        res = subprocess.run(
            ["git", "-C", p, "status", "--porcelain=v2", "--branch"],
            capture_output=True,
            text=True,
            timeout=3
        )
        if res.returncode != 0:
            return {
                "name": name,
                "path": p,
                "branch": "?",
                "error": res.stderr.strip() or "git error",
                "isError": True,
                "isDirty": False,
                "hasSync": False,
                "isClean": False,
                "ahead": 0,
                "behind": 0,
                "staged": 0,
                "unstaged": 0,
                "untracked": 0
            }

        branch = "HEAD"
        ahead = 0
        behind = 0
        staged = 0
        unstaged = 0
        untracked = 0

        for line in res.stdout.splitlines():
            if line.startswith("# branch.head "):
                branch = line.split()[2]
            elif line.startswith("# branch.ab "):
                parts = line.split()
                try:
                    ahead = int(parts[2].replace("+", ""))
                    behind = int(parts[3].replace("-", ""))
                except Exception:
                    pass
            elif line.startswith("1 ") or line.startswith("2 "):
                parts = line.split()
                if len(parts) > 1:
                    sub = parts[1]
                    if len(sub) >= 2:
                        if sub[0] != ".":
                            staged += 1
                        if sub[1] != ".":
                            unstaged += 1
            elif line.startswith("? "):
                untracked += 1
            elif line.startswith("u "):
                unstaged += 1

        is_dirty = (staged > 0 or unstaged > 0 or untracked > 0)
        has_sync = (ahead > 0 or behind > 0)

        return {
            "name": name,
            "path": p,
            "branch": branch,
            "ahead": ahead,
            "behind": behind,
            "staged": staged,
            "unstaged": unstaged,
            "untracked": untracked,
            "isDirty": is_dirty,
            "hasSync": has_sync,
            "isClean": not is_dirty and not has_sync,
            "isError": False
        }
    except Exception as e:
        return {
            "name": name,
            "path": p,
            "branch": "?",
            "error": str(e),
            "isError": True,
            "isDirty": False,
            "hasSync": False,
            "isClean": False,
            "ahead": 0,
            "behind": 0,
            "staged": 0,
            "unstaged": 0,
            "untracked": 0
        }

def main():
    repos, nongit_repos = get_configured_repos()
    results = []
    max_workers = min(12, max(len(repos) + len(nongit_repos), 1))
    with ThreadPoolExecutor(max_workers=max_workers) as executor:
        futures = [executor.submit(inspect_repo, p) for p in repos]
        futures += [executor.submit(inspect_repo, p, True) for p in nongit_repos]
        for f in futures:
            r = f.result()
            if r:
                results.append(r)

    # Sort repos: dirty/sync first, then name
    def sort_key(item):
        dirty_priority = 0 if item["isDirty"] else (1 if item["hasSync"] else (3 if item["isClean"] else 2))
        return (dirty_priority, item["name"].lower())

    results.sort(key=sort_key)

    total_count = len(results)
    dirty_count = sum(1 for r in results if r["isDirty"])
    sync_count = sum(1 for r in results if r["hasSync"])
    clean_count = sum(1 for r in results if r["isClean"])
    error_count = sum(1 for r in results if r.get("isError"))
    # A repo counted once, even if it is both dirty and out of sync
    attention_count = sum(1 for r in results if r["isDirty"] or r["hasSync"] or r.get("isError"))

    output = {
        "repos": results,
        "totalCount": total_count,
        "dirtyCount": dirty_count,
        "syncCount": sync_count,
        "cleanCount": clean_count,
        "errorCount": error_count,
        "attentionCount": attention_count
    }
    print(json.dumps(output))

if __name__ == "__main__":
    main()
