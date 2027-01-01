#!/usr/bin/env python3
"""Collect Git repository status for the sources listed in the user's vault config.

Configuration lives in the secrets vault (~/.ssh/secrets/git-status.json), or
the path given by GIT_STATUS_CONFIG. There are no built-in repository paths,
source fallbacks, or ignored directory lists in this script.
"""

import fnmatch
import json
import os
import subprocess
from concurrent.futures import ThreadPoolExecutor

DEFAULT_CONFIG_PATH = "~/.ssh/secrets/git-status.json"


def config_path():
    return os.path.expanduser(os.environ.get("GIT_STATUS_CONFIG") or DEFAULT_CONFIG_PATH)


def load_config():
    path = config_path()
    if not os.path.isfile(path):
        return None, "Git status config not found: %s" % path
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
    except Exception as e:
        return None, "Invalid Git status config (%s): %s" % (path, e)
    if not isinstance(data, dict):
        return None, "Invalid Git status config: expected a JSON object"
    sources = data.get("sources")
    if not isinstance(sources, list) or not sources:
        return None, "Invalid Git status config: 'sources' must be a non-empty list"
    if not isinstance(data.get("ignoreDirs", []), list):
        return None, "Invalid Git status config: 'ignoreDirs' must be a list"
    return data, None


def is_git_repo(path):
    # .git may be a directory (normal clone) or a file (worktree/submodule).
    return os.path.exists(os.path.join(path, ".git"))


def is_ignored_path(path, root, patterns):
    if not patterns:
        return False
    rel = os.path.relpath(path, root).replace(os.sep, "/")
    return any(fnmatch.fnmatch(rel, pattern) for pattern in patterns)


def scan_directory(directory, root, depth, max_depth, nongit_depth, ignored_names, ignored_patterns, add):
    try:
        entries = sorted(os.scandir(directory), key=lambda e: e.name.lower())
    except OSError:
        return
    for entry in entries:
        try:
            if not entry.is_dir(follow_symlinks=False):
                continue
        except OSError:
            continue
        name = entry.name
        if name.startswith(".") or name in ignored_names:
            continue
        path = entry.path
        if is_ignored_path(path, root, ignored_patterns):
            continue
        if is_git_repo(path):
            add(path, False)
            # A repository is a leaf: never descend into its subdirectories.
            continue
        if nongit_depth is not None and depth == nongit_depth:
            add(path, True)
        if depth < max_depth:
            scan_directory(path, root, depth + 1, max_depth, nongit_depth, ignored_names, ignored_patterns, add)


def collect_entries(config):
    ignored = {d for d in config.get("ignoreDirs", []) if isinstance(d, str) and d}
    ignored.add(".git")
    entries = []
    seen = set()
    problems = []

    def add(path, no_git):
        try:
            real = os.path.realpath(path)
        except OSError:
            return
        if real in seen:
            return
        seen.add(real)
        label = os.path.relpath(path, os.path.expanduser("~"))
        if label.startswith(".."):
            label = path
        entries.append((path, no_git, label))

    for src in config["sources"]:
        if not isinstance(src, dict) or not isinstance(src.get("path"), str) or not src["path"].strip():
            problems.append("Invalid source entry: %s" % json.dumps(src))
            continue
        mode = src.get("mode", "repo")
        raw_path = src["path"].strip()
        root = os.path.abspath(os.path.expanduser(raw_path))
        if not os.path.isdir(root):
            problems.append("Source path not found: %s" % raw_path)
            continue
        if mode == "repo":
            add(root, not is_git_repo(root))
            continue
        if mode != "scan":
            problems.append("Unknown source mode '%s' for %s" % (mode, raw_path))
            continue
        max_depth = src.get("maxDepth", 1)
        nongit_depth = src.get("nonGitDepth")
        if isinstance(max_depth, bool) or not isinstance(max_depth, int) or max_depth < 1:
            problems.append("Invalid maxDepth for %s" % raw_path)
            continue
        if nongit_depth is not None and (isinstance(nongit_depth, bool) or not isinstance(nongit_depth, int) or nongit_depth < 1):
            problems.append("Invalid nonGitDepth for %s" % raw_path)
            continue
        raw_ignore = src.get("ignore", [])
        if not isinstance(raw_ignore, list) or any(not isinstance(p, str) or not p for p in raw_ignore):
            problems.append("Invalid ignore list for %s" % raw_path)
            continue
        ignored_patterns = [p.rstrip("/") for p in raw_ignore]
        scan_directory(root, root, 1, max_depth, nongit_depth, ignored, ignored_patterns, add)

    return entries, problems


def base_result(name, path, label=""):
    return {
        "name": name,
        "path": path,
        "label": label,
        "branch": "",
        "error": "",
        "isError": False,
        "isNoGit": False,
        "isDirty": False,
        "hasSync": False,
        "isClean": False,
        "hasRemote": False,
        "remoteName": "",
        "remoteUrl": "",
        "hasUpstream": False,
        "noRemote": False,
        "noUpstream": False,
        "unpushed": 0,
        "isNoBackup": False,
        "ahead": 0,
        "behind": 0,
        "staged": 0,
        "unstaged": 0,
        "untracked": 0,
    }


def error_item(name, path, error, no_git=False, label=""):
    item = base_result(name, path, label)
    item["error"] = error
    item["isError"] = True
    item["isNoGit"] = no_git
    return item


def inspect_repo(repo_path, no_git=False, label=""):
    p = os.path.abspath(os.path.expanduser(repo_path))
    name = os.path.basename(p) or p
    if no_git or not is_git_repo(p):
        return error_item(name, p, "No git repository", no_git=True, label=label)

    try:
        res = subprocess.run(
            ["git", "-C", p, "status", "--porcelain=v2", "--branch"],
            capture_output=True,
            text=True,
            timeout=3,
        )
        if res.returncode != 0:
            r = error_item(name, p, res.stderr.strip() or "git error", label=label)
            r["branch"] = "?"
            return r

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

        is_dirty = staged > 0 or unstaged > 0 or untracked > 0
        has_sync = ahead > 0 or behind > 0

        # Backup checks: a repository is only backed up when it has a remote
        # and the current branch has an upstream to push to.
        has_remote = False
        remote_name = ""
        remote_url = ""
        try:
            rem = subprocess.run(
                ["git", "-C", p, "remote"],
                capture_output=True, text=True, timeout=3,
            )
            remote_names = [line.strip() for line in rem.stdout.splitlines() if line.strip()]
            if rem.returncode == 0 and remote_names:
                has_remote = True
                remote_name = remote_names[0]
                url_res = subprocess.run(
                    ["git", "-C", p, "remote", "get-url", remote_name],
                    capture_output=True, text=True, timeout=3,
                )
                if url_res.returncode == 0:
                    remote_url = url_res.stdout.strip()
        except Exception:
            pass

        has_upstream = False
        if has_remote:
            try:
                up = subprocess.run(
                    ["git", "-C", p, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"],
                    capture_output=True, text=True, timeout=3,
                )
                has_upstream = up.returncode == 0 and bool(up.stdout.strip())
            except Exception:
                pass

        unpushed = 0
        if has_remote:
            try:
                unp = subprocess.run(
                    ["git", "-C", p, "rev-list", "--count", "HEAD", "--not", "--remotes"],
                    capture_output=True, text=True, timeout=3,
                )
                if unp.returncode == 0:
                    unpushed = int(unp.stdout.strip() or "0")
            except Exception:
                pass

        no_remote = not has_remote
        no_upstream = has_remote and not has_upstream
        is_no_backup = no_remote or no_upstream

        r = base_result(name, p, label)
        r.update({
            "branch": branch,
            "ahead": ahead,
            "behind": behind,
            "staged": staged,
            "unstaged": unstaged,
            "untracked": untracked,
            "isDirty": is_dirty,
            "hasSync": has_sync,
            "hasRemote": has_remote,
            "remoteName": remote_name,
            "remoteUrl": remote_url,
            "hasUpstream": has_upstream,
            "noRemote": no_remote,
            "noUpstream": no_upstream,
            "unpushed": unpushed,
            "isNoBackup": is_no_backup,
            "isClean": not is_dirty and not has_sync and not is_no_backup,
        })
        return r
    except Exception as e:
        r = error_item(name, p, str(e), label=label)
        r["branch"] = "?"
        return r


def summarize(repos, error=""):
    dirty_count = sum(1 for r in repos if r["isDirty"])
    sync_count = sum(1 for r in repos if r["hasSync"])
    clean_count = sum(1 for r in repos if r["isClean"])
    error_count = sum(1 for r in repos if r.get("isError"))
    no_remote_count = sum(1 for r in repos if r.get("noRemote"))
    no_upstream_count = sum(1 for r in repos if r.get("noUpstream"))
    unpushed_count = sum(1 for r in repos if r.get("unpushed", 0) > 0)
    no_backup_count = sum(1 for r in repos if r.get("isNoBackup"))
    attention_count = sum(
        1 for r in repos
        if r["isDirty"] or r["hasSync"] or r.get("isError") or r.get("isNoGit")
        or r.get("isNoBackup") or r.get("unpushed", 0) > 0
    )
    return {
        "error": error,
        "repos": repos,
        "totalCount": len(repos),
        "dirtyCount": dirty_count,
        "syncCount": sync_count,
        "cleanCount": clean_count,
        "errorCount": error_count,
        "noRemoteCount": no_remote_count,
        "noUpstreamCount": no_upstream_count,
        "unpushedCount": unpushed_count,
        "noBackupCount": no_backup_count,
        "attentionCount": attention_count,
    }


def main():
    config, config_error = load_config()
    if config_error:
        print(json.dumps(summarize([], config_error)))
        return

    entries, problems = collect_entries(config)
    results = []
    max_workers = min(12, max(len(entries) + len(problems), 1))
    with ThreadPoolExecutor(max_workers=max_workers) as executor:
        futures = [executor.submit(inspect_repo, p, no_git, label) for p, no_git, label in entries]
        futures += [executor.submit(error_item, "Source", "", msg) for msg in problems]
        for f in futures:
            r = f.result()
            if r:
                results.append(r)

    def sort_key(item):
        dirty_priority = 0 if item["isDirty"] else (
            1 if item["hasSync"] else (3 if item["isClean"] else 2)
        )
        return (dirty_priority, item["name"].lower())

    results.sort(key=sort_key)
    print(json.dumps(summarize(results)))


if __name__ == "__main__":
    main()
