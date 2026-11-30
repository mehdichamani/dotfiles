function prs --description "Check status of your GitHub PRs on external repositories"
    argparse 'h/help' 'a/all' 'o/open' 'm/merged' -- $argv
    or return 1

    if set -q _flag_help
        echo "Usage: prs [OPTIONS]"
        echo ""
        echo "List and check the status of your GitHub Pull Requests."
        echo "By default, shows only PRs in external repositories (not owned by you)."
        echo ""
        echo "Options:"
        echo "  -o, --open     Show only open PRs"
        echo "  -m, --merged   Show only merged PRs"
        echo "  -a, --all      Include your own repositories as well"
        echo "  -h, --help     Show this help message"
        return 0
    end

    if not type -q gh
        echo (set_color red)"Error: 'gh' CLI is not installed."(set_color normal) >&2
        return 1
    end

    set -l mode "external"
    if set -q _flag_all
        set mode "all"
    end

    set -l state_filter ""
    if set -q _flag_open
        set state_filter "open"
    else if set -q _flag_merged
        set state_filter "merged"
    end

    python3 -c '
import concurrent.futures
import json
import subprocess
import sys
import threading
import time

mode = sys.argv[1]
state_filter = sys.argv[2]

stop_event = threading.Event()
is_tty = sys.stderr.isatty()

def spin():
    frames = "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏"
    i = 0
    while not stop_event.is_set():
        sys.stderr.write(f"\r\033[36m{frames[i % len(frames)]}\033[0m Fetching GitHub PRs...")
        sys.stderr.flush()
        i += 1
        stop_event.wait(0.08)
    sys.stderr.write("\r\033[K")
    sys.stderr.flush()

spinner = threading.Thread(target=spin, daemon=True) if is_tty else None
if spinner:
    spinner.start()

def run_gh(args):
    return subprocess.run(["gh", *args], capture_output=True, text=True)

try:
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        f_user = pool.submit(run_gh, ["api", "user", "--jq", ".login"])
        f_prs = pool.submit(
            run_gh,
            [
                "search", "prs", "--author=@me", "--limit=100",
                "--json", "number,title,state,repository,url,createdAt,isDraft",
            ],
        )
        res_user = f_user.result()
        res_prs = f_prs.result()
finally:
    if spinner:
        stop_event.set()
        spinner.join()

if res_user.returncode != 0 or not res_user.stdout.strip():
    sys.stderr.write("\033[31mError: Failed to get GitHub user. Check gh auth status or network/proxy.\033[0m\n")
    sys.exit(1)

if res_prs.returncode != 0 or not res_prs.stdout.strip():
    sys.stderr.write("\033[31mError: Failed to fetch PRs from GitHub.\033[0m\n")
    sys.exit(1)

me = res_user.stdout.strip().lower()
prs = json.loads(res_prs.stdout)

filtered = []
for pr in prs:
    repo = pr["repository"]["nameWithOwner"]
    owner = repo.split("/")[0].lower()
    if mode == "external" and owner == me:
        continue
    if state_filter and pr["state"] != state_filter:
        continue
    filtered.append(pr)

if not filtered:
    print("\033[33mNo matching PRs found.\033[0m")
    sys.exit(0)

counts = {"open": 0, "merged": 0, "closed": 0}
by_repo = {}
for pr in filtered:
    st = pr["state"]
    counts[st] = counts.get(st, 0) + 1
    repo = pr["repository"]["nameWithOwner"]
    by_repo.setdefault(repo, []).append(pr)

n_open = counts["open"]
n_merged = counts["merged"]
n_closed = counts["closed"]
print(
    f"\033[1;36mPRs ({len(filtered)})\033[0m  "
    f"\033[32m● Open: {n_open}\033[0m  "
    f"\033[35m● Merged: {n_merged}\033[0m  "
    f"\033[31m● Closed: {n_closed}\033[0m"
)

colors = {
    "open": "\033[32m",
    "merged": "\033[35m",
    "closed": "\033[31m",
}

for repo, items in by_repo.items():
    print(f"\n\033[1m{repo}\033[0m ({len(items)})")
    for p in items:
        st = p["state"]
        label = "DRAFT" if p.get("isDraft") and st == "open" else st.upper()
        c = "\033[33m" if label == "DRAFT" else colors.get(st, "")
        dt = p["createdAt"][:10]
        num = p["number"]
        title = p["title"]
        url = p["url"]
        print(f"  {c}[{label:<6}]\033[0m #{num} \033[90m({dt})\033[0m {title}")
        print(f"           \033[4;90m{url}\033[0m")
' "$mode" "$state_filter"
end
