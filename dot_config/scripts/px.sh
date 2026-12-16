#!/usr/bin/env bash
# ==============================================================================
# Unified CLI, GUI & System Proxy Manager
# Supports execution directly (bash/zsh) or evaluation/sourcing in Bash & Fish
# ==============================================================================

_proxy_default_presets=(
    "http://localhost:10808|PattN"
    "socks5h://127.0.0.1:10808|PattN SOCKS5"
    "http://localhost:10809|SingBox"
    "socks5h://127.0.0.1:10809|SingBox SOCKS5"    
    "http://localhost:10810|FirefoxVPN"
    "socks5h://127.0.0.1:10810|FirefoxVPN SOCKS5"
    "http://localhost:12334|Hiddify"
    "socks5h://127.0.0.1:12334|Hiddify SOCKS5"
    "http://localhost:3067|Karing"
    "socks5h://127.0.0.1:3067|Karing SOCKS5"
    "http://192.168.0.101:10808|S24 HomeLAN"
    "http://192.168.1.101:10808|S24 WorkFiber"
    "http://172.20.0.101:10808|S24 WorkPishgaman"
)
_proxy_default_no_proxy="localhost,127.0.0.1,::1,localaddress,.local,192.168.0.0/16,10.0.0.0/8,172.16.0.0/12"
# GNOME GSettings equivalents for _proxy_default_no_proxy. GSettings does not
# understand the "localaddress" token, so it is represented as *.local instead.
_proxy_gui_ignore_hosts=(
    "localhost"
    "127.0.0.1"
    "::1"
    "*.local"
    "192.168.0.0/16"
    "10.0.0.0/8"
    "172.16.0.0/12"
)
# --- Platform Detection ---
_proxy_is_termux() {
    if [ -n "${TERMUX_VERSION:-}" ]; then
        return 0
    fi
    case "${PREFIX:-}" in
        *com.termux*) return 0 ;;
    esac
    return 1
}

# GSettings-based GUI proxy only exists on GNOME desktops. Termux ships the
# gsettings binary from GLib but without the proxy schema, so the call only
# fails silently there. Probe once per process; desktop behavior is unchanged.
_proxy_gui_available() {
    if [ "${_proxy_gui_avail:-}" = "1" ]; then
        return 0
    fi
    if [ "${_proxy_gui_avail:-}" = "0" ]; then
        return 1
    fi
    _proxy_gui_avail=0
    if ! command -v gsettings >/dev/null 2>&1; then
        return 1
    fi
    if _proxy_is_termux; then
        if ! gsettings get org.gnome.system.proxy mode >/dev/null 2>&1; then
            return 1
        fi
    fi
    _proxy_gui_avail=1
    return 0
}

_proxy_have_root() {
    [ "$(id -u)" = "0" ] && return 0
    command -v sudo >/dev/null 2>&1 && return 0
    command -v tsu >/dev/null 2>&1 && return 0
    return 1
}

# Run a privileged command: direct as root, sudo/tsu when available, otherwise
# skip with a short notice instead of spamming "sudo: command not found".
_proxy_root_cmd() {
    if [ "$(id -u)" = "0" ]; then
        "$@"
        return $?
    fi
    if command -v sudo >/dev/null 2>&1; then
        sudo "$@"
        return $?
    fi
    if command -v tsu >/dev/null 2>&1; then
        tsu -c "$(printf '%q ' "$@")"
        return $?
    fi
    printf "  ${_proxy_c_yellow}! Root access (sudo/tsu) not available, skipping: %s${_proxy_c_reset}\n" "$1"
    return 1
}

_proxy_state_file="$HOME/.config/proxy_state"
_proxy_last_used_file="$HOME/.config/proxy_last_used"
_proxy_apt_dir="/etc/apt/apt.conf.d"
if _proxy_is_termux; then
    # Termux's /etc points to /system/etc, but its apt (pkg) reads the config
    # from $PREFIX/etc/apt, which the Termux user owns and can write directly.
    _proxy_apt_dir="$PREFIX/etc/apt/apt.conf.d"
fi
_proxy_apt_file="$_proxy_apt_dir/99proxy"
_proxy_docker_systemd_dir="/etc/systemd/system/docker.service.d"
_proxy_docker_systemd_file="$_proxy_docker_systemd_dir/http-proxy.conf"
_proxy_docker_config_file="$HOME/.docker/config.json"
_proxy_npmrc="${NPM_CONFIG_USERCONFIG:-$HOME/.npmrc}"

# ANSI Colors
_proxy_c_cyan="\033[36m"
_proxy_c_green="\033[32m"
_proxy_c_yellow="\033[33m"
_proxy_c_red="\033[31m"
_proxy_c_blue="\033[34m"
_proxy_c_dim="\033[90m"
_proxy_c_bold="\033[1m"
_proxy_c_reset="\033[0m"

_proxy_preset_url() {
    local entry="$1"
    echo "${entry%%|*}"
}

_proxy_preset_desc() {
    local entry="$1"
    if [[ "$entry" == *"|"* ]]; then
        echo "${entry#*|}"
    else
        echo ""
    fi
}

_proxy_is_port_open() {
    local host="$1"
    local port="$2"
    if command -v nc >/dev/null 2>&1; then
        nc -z -w 1 "$host" "$port" >/dev/null 2>&1
        return $?
    fi
    python3 -c "
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.settimeout(0.1)
try:
    s.connect(('$host', int('$port')))
    s.close()
    sys.exit(0)
except Exception:
    sys.exit(1)
" 2>/dev/null
}

_proxy_check_all() {
    local json_output=0
    if [ "$1" = "--json" ] || [ "$2" = "--json" ]; then
        json_output=1
    fi

    # Pass presets into python to perform concurrent port check and health/connectivity tests
    python3 -c "
import urllib.request, time, json, sys, socket
from concurrent.futures import ThreadPoolExecutor

presets = [
$([ -n "$_proxy_default_presets" ] && for p in "${_proxy_default_presets[@]}"; do echo "    \"$p\","; done)
]

def test_preset(entry):
    parts = entry.split('|')
    url = parts[0]
    desc = parts[1] if len(parts) > 1 else ''

    # Parse host & port
    raw_host_port = url.split('://', 1)[-1].split('/')[0]
    if ':' in raw_host_port:
        host, port_str = raw_host_port.rsplit(':', 1)
        port = int(port_str)
    else:
        host, port = raw_host_port, 8080

    # 1. Port Open Check
    port_open = False
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(0.2)
    try:
        s.connect((host, port))
        s.close()
        port_open = True
    except Exception:
        pass

    # 2. Internet / Health Check
    internet_ok = False
    latency = None
    if port_open:
        proxy_handler_url = url.replace('socks5h://', 'socks5://')
        handler = urllib.request.ProxyHandler({'http': proxy_handler_url, 'https': proxy_handler_url})
        opener = urllib.request.build_opener(handler)
        start = time.time()
        try:
            req = urllib.request.Request('https://cp.cloudflare.com/', headers={'User-Agent': 'curl/8.0'})
            with opener.open(req, timeout=1.8) as resp:
                if resp.status in (200, 204):
                    internet_ok = True
                    latency = int((time.time() - start) * 1000)
        except Exception:
            pass

    return {
        'url': url,
        'desc': desc,
        'port_open': port_open,
        'internet_ok': internet_ok,
        'ok': internet_ok,
        'latency': latency
    }

with ThreadPoolExecutor(max_workers=len(presets) or 1) as ex:
    results = list(ex.map(test_preset, presets))

if $json_output == 1:
    print(json.dumps(results, indent=2))
else:
    c_cyan = '\033[36m'
    c_green = '\033[32m'
    c_red = '\033[31m'
    c_dim = '\033[90m'
    c_reset = '\033[0m'

    print(f'{c_cyan}=== Proxy Live Health & Latency Check ==={c_reset}\n')
    print(f'  {c_dim}{\"#\":<3} {\"Port\":<8} {\"Net\":<8} {\"Latency\":<9} {\"Description\":<20} {\"URL\"}{c_reset}')
    print(f'  {c_dim}{\"-\"*3} {\"-\"*8} {\"-\"*8} {\"-\"*9} {\"-\"*20} {\"-\"*28}{c_reset}')
    for idx, r in enumerate(results, 1):
        if r['port_open']:
            p_badge = f'{c_green}● OPEN{c_reset}'
        else:
            p_badge = f'{c_dim}○ DOWN{c_reset}'

        if r['internet_ok']:
            n_badge = f'{c_green}● PASS{c_reset}'
            lat = f'{c_green}{r[\"latency\"]} ms{c_reset}'
        elif r['port_open']:
            n_badge = f'{c_red}✗ FAIL{c_reset}'
            lat = f'{c_dim}---{c_reset}'
        else:
            n_badge = f'{c_dim}---{c_reset}'
            lat = f'{c_dim}---{c_reset}'

        print(f'  [{idx}] {p_badge:<17} {n_badge:<17} {lat:<18} {r[\"desc\"]:<20} {c_dim}-> {r[\"url\"]}{c_reset}')
    print('')
"
}

_proxy_rotate_next() {
    # Find the next healthy proxy and switch to it
    local next_target
    next_target=$(python3 -c "
import urllib.request, json, sys, os
from concurrent.futures import ThreadPoolExecutor

presets = [
$([ -n "$_proxy_default_presets" ] && for p in "${_proxy_default_presets[@]}"; do echo "    \"$p\","; done)
]

# Read current proxy
current = os.environ.get('http_proxy') or os.environ.get('HTTP_PROXY') or ''
state_file = os.path.expanduser('$_proxy_state_file')
if not current and os.path.isfile(state_file):
    try:
        with open(state_file) as f:
            current = f.read().strip()
    except Exception:
        pass

def test_preset(entry):
    url = entry.split('|')[0]
    proxy_handler_url = url.replace('socks5h://', 'socks5://')
    handler = urllib.request.ProxyHandler({'http': proxy_handler_url, 'https': proxy_handler_url})
    opener = urllib.request.build_opener(handler)
    try:
        req = urllib.request.Request('https://cp.cloudflare.com/', headers={'User-Agent': 'curl/8.0'})
        with opener.open(req, timeout=1.8) as resp:
            if resp.status in (200, 204):
                return (url, True)
    except Exception:
        pass
    return (url, False)

with ThreadPoolExecutor(max_workers=len(presets) or 1) as ex:
    tested = list(ex.map(test_preset, presets))

working = [u for u, ok in tested if ok]
if not working:
    sys.exit(1)

# Pick next working proxy that is NOT current
candidates = [u for u in working if u != current]
if candidates:
    print(candidates[0])
else:
    print(working[0])
" 2>/dev/null)

    if [ -n "$next_target" ]; then
        echo "$next_target"
        return 0
    fi
    return 1
}

_proxy_help() {
    printf "${_proxy_c_cyan}Usage:${_proxy_c_reset}\n"
    printf "  px [URL|PORT|ALIAS]      Quick: set proxy for CLI + GUI (no sudo) [Default]\n"
    printf "  px check [--json]        Test all proxies for real internet connectivity & latency\n"
    printf "  px next [flags]          Auto-switch to the next healthy working proxy\n"
    printf "  px --quick [URL|PORT]    Quick: set proxy for CLI + GUI (no sudo)\n"
    printf "  px --all [URL|PORT]      Deep: set proxy for All (CLI + GUI + systemd/Docker + APT)\n"
    printf "  px --deep [URL|PORT]     Same as --all\n"
    printf "  px off                   Quick: clear proxy from CLI + GUI\n"
    printf "  px off --all             Deep: clear proxy from CLI, GUI, systemd/Docker, and APT\n"
    printf "  px status                Show current proxy status across all targets\n"
    printf "  withproxy <command>         Run a command temporarily with proxy (falls back to default preset)\n"
    printf "  noproxy <command>           Run a single command temporarily without proxy\n"
    printf "  px --help, -h            Show this help message\n"
    printf "  px                       Interactive menu\n\n"
    printf "${_proxy_c_cyan}Flags:${_proxy_c_reset}\n"
    printf "  -q, --quick                 Quick: CLI + GUI only (no sudo)\n"
    printf "  -d, --deep                  Deep: CLI + GUI + systemd/Docker + APT (needs sudo)\n"
    printf "  -a, --all                   Alias for --deep\n\n"
    printf "${_proxy_c_cyan}Examples:${_proxy_c_reset}\n"
    printf "  px check                 -> Test internet connection through all proxies\n"
    printf "  px next                  -> Auto-switch to next healthy proxy\n"
    printf "  px pattn                 -> Set to PattN (http://localhost:10808)\n"
    printf "  px firefox               -> Set to FirefoxVPN (http://localhost:10810)\n"
    printf "  px 3067                  -> Quick (CLI + GUI): http://localhost:3067\n"
    printf "  px --all 3067            -> Deep (All): http://localhost:3067\n"
    printf "  px socks5://127.0.0.1:1080\n"
    printf "  px off\n"
    printf "  px off --all\n"
    printf "  withproxy curl ifconfig.me\n"
    printf "  noproxy curl ifconfig.me\n\n"
    printf "${_proxy_c_dim}Termux: GUI/systemd/Docker are skipped; --deep also configures pkg/apt without sudo.${_proxy_c_reset}\n"
}

_proxy_normalize() {
    local val="$1"
    # Trim whitespace
    val="$(echo "$val" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    if [ -z "$val" ]; then
        return 1
    fi

    # Aliases
    case "${val,,}" in
        pattn|xray|v2ray)
            echo "http://localhost:10808"
            return 0
            ;;
        firefox|firefoxvpn|arman)
            echo "http://localhost:10810"
            return 0
            ;;
        phone|s24|mobile)
            echo "http://192.168.0.101:10808"
            return 0
            ;;
    esac

    # Upgrade socks:// or socks5:// to socks5h://
    if echo "$val" | grep -qE '^socks(5)?://'; then
        echo "$val" | sed -E 's/^socks(5)?:\/\//socks5h:\/\//'
        return 0
    fi

    # If scheme exists
    if echo "$val" | grep -qE '^[a-zA-Z0-9+-]+://'; then
        echo "$val"
        return 0
    fi

    # Strip leading colon
    val="${val#:}"

    # Port only (digits)
    if echo "$val" | grep -qE '^[0-9]+$'; then
        echo "http://localhost:$val"
        return 0
    fi

    # host:port or general
    echo "http://$val"
    return 0
}

_proxy_parse_url() {
    local url="$1"
    # One field per line: scheme, host, port, username, password.
    # Credentials are URL-decoded so px --all http://user:pass@host:port works.
    python3 - "$url" <<'PY' 2>/dev/null
import sys
import urllib.parse

u = urllib.parse.urlparse(sys.argv[1])
scheme = u.scheme or 'http'
host = u.hostname or '127.0.0.1'
try:
    port = u.port or (1080 if 'socks' in scheme else 8080)
except ValueError:
    port = 0
username = urllib.parse.unquote(u.username or '')
password = urllib.parse.unquote(u.password or '')

print(scheme)
print(host)
print(port)
print(username)
print(password)
PY
}

# --- CLI Layer ---
# npm config files are plain ini; editing the proxy keys directly avoids
# spawning node/npm (which costs ~0.6s per call on Termux) and keeps the exact
# same end state npm writes. Other keys and comments are preserved.
_proxy_npmrc_get() {
    local key="$1"
    [ -f "$_proxy_npmrc" ] || return 1
    sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*//p" "$_proxy_npmrc" | tail -n 1
}

_proxy_npmrc_apply() {
    local value="$1" tmp mode=""
    mkdir -p "$(dirname "$_proxy_npmrc")" 2>/dev/null
    if [ -f "$_proxy_npmrc" ]; then
        mode="$(stat -c '%a' "$_proxy_npmrc" 2>/dev/null)"
    fi
    tmp="$(mktemp "${_proxy_npmrc}.XXXXXX" 2>/dev/null)" || return 1
    if [ -f "$_proxy_npmrc" ]; then
        awk -v val="$value" '
            /^[[:space:]]*(proxy|https-proxy|http-proxy)[[:space:]]*=/ { next }
            { print }
            END {
                if (val != "") {
                    print "proxy=" val
                    print "https-proxy=" val
                }
            }
        ' "$_proxy_npmrc" > "$tmp"
    else
        if [ -z "$value" ]; then
            rm -f "$tmp"
            return 0
        fi
        printf 'proxy=%s\nhttps-proxy=%s\n' "$value" "$value" > "$tmp"
    fi
    mv -f "$tmp" "$_proxy_npmrc" || return 1
    if [ -n "$mode" ]; then
        chmod "$mode" "$_proxy_npmrc" 2>/dev/null
    fi
    if [ ! -s "$_proxy_npmrc" ]; then
        rm -f "$_proxy_npmrc"
    fi
    return 0
}

_proxy_npm_set() {
    local target="$1"
    if ! command -v npm >/dev/null 2>&1 && [ ! -f "$_proxy_npmrc" ]; then
        return 0
    fi
    if [ "$(_proxy_npmrc_get proxy)" = "$target" ] && \
       [ "$(_proxy_npmrc_get https-proxy)" = "$target" ]; then
        printf "  ${_proxy_c_green}✓ NPM Proxy set -> %s${_proxy_c_reset}\n" "$target"
        return 0
    fi
    if _proxy_npmrc_apply "$target"; then
        printf "  ${_proxy_c_green}✓ NPM Proxy set -> %s${_proxy_c_reset}\n" "$target"
    else
        printf "  ${_proxy_c_red}✗ Failed to configure NPM proxy${_proxy_c_reset}\n"
    fi
}

_proxy_npm_off() {
    if ! command -v npm >/dev/null 2>&1 && [ ! -f "$_proxy_npmrc" ]; then
        return 0
    fi
    if _proxy_npmrc_apply ""; then
        printf "  ${_proxy_c_yellow}✓ NPM Proxy cleared${_proxy_c_reset}\n"
    else
        printf "  ${_proxy_c_red}✗ Failed to clear NPM proxy${_proxy_c_reset}\n"
    fi
}

# --- Git & SSH Layer (Keep direct, unset legacy proxies) ---
_proxy_git_ssh_set() {
    # Ensure git config and environment stay direct and clean
    unset GIT_SSH_COMMAND
    if command -v git >/dev/null 2>&1; then
        git config --global --unset http.https://github.com.proxy 2>/dev/null || true
        git config --global --unset core.sshCommand 2>/dev/null || true
    fi
}

_proxy_git_ssh_off() {
    unset GIT_SSH_COMMAND
    if command -v git >/dev/null 2>&1; then
        git config --global --unset http.https://github.com.proxy 2>/dev/null || true
        git config --global --unset core.sshCommand 2>/dev/null || true
    fi
}

_proxy_state_save() {
    local target="$1" current=""
    if [ -s "$_proxy_state_file" ]; then
        current="$(cat "$_proxy_state_file" 2>/dev/null)"
    fi
    if [ "$current" != "$target" ]; then
        printf '%s\n' "$target" > "$_proxy_state_file"
    fi
    if [ -s "$_proxy_last_used_file" ]; then
        current="$(cat "$_proxy_last_used_file" 2>/dev/null)"
    else
        current=""
    fi
    if [ "$current" != "$target" ]; then
        printf '%s\n' "$target" > "$_proxy_last_used_file"
    fi
}

_proxy_cli_set() {
    local target="$1"
    export http_proxy="$target"
    export https_proxy="$target"
    export HTTP_PROXY="$target"
    export HTTPS_PROXY="$target"
    export all_proxy="$target"
    export ALL_PROXY="$target"
    export no_proxy="$_proxy_default_no_proxy"
    export NO_PROXY="$_proxy_default_no_proxy"
    _proxy_state_save "$target"
    printf "  ${_proxy_c_green}✓ CLI (Shell & Git) set -> %s${_proxy_c_reset}\n" "$target"
    _proxy_npm_set "$target"
    _proxy_git_ssh_set "$target"
}

_proxy_cli_off() {
    unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY no_proxy NO_PROXY
    rm -f "$_proxy_state_file"
    printf "  ${_proxy_c_yellow}✓ CLI (Shell & Git) cleared${_proxy_c_reset}\n"
    _proxy_npm_off
    _proxy_git_ssh_off
}

# --- GUI Layer (GSettings) ---
_proxy_gui_apply_ignore_hosts() {
    local -a entries=()
    local item escaped
    for item in "${_proxy_gui_ignore_hosts[@]}"; do
        escaped=${item//\\/\\\\}
        escaped=${escaped//\'/\\\'}
        entries+=("'$escaped'")
    done
    local IFS=','
    gsettings set org.gnome.system.proxy ignore-hosts "[${entries[*]}]" 2>/dev/null
}

_proxy_gui_clear_http() {
    gsettings set org.gnome.system.proxy.http host '' 2>/dev/null
    gsettings set org.gnome.system.proxy.http port 0 2>/dev/null
    gsettings set org.gnome.system.proxy.https host '' 2>/dev/null
    gsettings set org.gnome.system.proxy.https port 0 2>/dev/null
    gsettings set org.gnome.system.proxy.http use-authentication false 2>/dev/null
    gsettings set org.gnome.system.proxy.http authentication-user '' 2>/dev/null
    gsettings set org.gnome.system.proxy.http authentication-password '' 2>/dev/null
}

_proxy_gui_clear_socks() {
    gsettings set org.gnome.system.proxy.socks host '' 2>/dev/null
    gsettings set org.gnome.system.proxy.socks port 0 2>/dev/null
}

_proxy_gui_set() {
    local target="$1"
    if ! _proxy_gui_available; then
        printf "  ${_proxy_c_dim}- GUI (GSettings) skipped: proxy schema unavailable${_proxy_c_reset}\n"
        return 0
    fi

    local -a parsed=()
    mapfile -t parsed < <(_proxy_parse_url "$target")
    local scheme="${parsed[0]:-}" host="${parsed[1]:-}" port="${parsed[2]:-}"
    local username="${parsed[3]:-}" password="${parsed[4]:-}"
    if [ -z "$host" ] || [ -z "$port" ] || [ "$port" = "0" ]; then
        printf "  ${_proxy_c_red}✗ Failed to parse proxy address for GUI${_proxy_c_reset}\n"
        return 1
    fi

    gsettings set org.gnome.system.proxy mode 'manual' 2>/dev/null
    _proxy_gui_apply_ignore_hosts

    if [[ "$scheme" == *socks* ]]; then
        # Keep SOCKS separate and clear stale HTTP settings: with
        # use-same-proxy=true GNOME uses the HTTP proxy for every protocol.
        gsettings set org.gnome.system.proxy use-same-proxy false 2>/dev/null
        _proxy_gui_clear_http
        gsettings set org.gnome.system.proxy.socks host "$host" 2>/dev/null
        gsettings set org.gnome.system.proxy.socks port "$port" 2>/dev/null
        if [ -n "$username" ]; then
            printf "  ${_proxy_c_yellow}! SOCKS credentials are not supported by GSettings; username/password ignored${_proxy_c_reset}\n"
        fi
        printf "  ${_proxy_c_green}✓ GUI Proxy (GSettings SOCKS) set -> %s:%s${_proxy_c_reset}\n" "$host" "$port"
    else
        # HTTP/HTTPS mode: use the HTTP proxy for all protocols and remove any
        # stale SOCKS settings left by a previous invocation.
        gsettings set org.gnome.system.proxy use-same-proxy true 2>/dev/null
        _proxy_gui_clear_socks
        gsettings set org.gnome.system.proxy.http host "$host" 2>/dev/null
        gsettings set org.gnome.system.proxy.http port "$port" 2>/dev/null
        gsettings set org.gnome.system.proxy.https host "$host" 2>/dev/null
        gsettings set org.gnome.system.proxy.https port "$port" 2>/dev/null
        if [ -n "$username" ]; then
            gsettings set org.gnome.system.proxy.http use-authentication true 2>/dev/null
            gsettings set org.gnome.system.proxy.http authentication-user "$username" 2>/dev/null
            gsettings set org.gnome.system.proxy.http authentication-password "$password" 2>/dev/null
            printf "  ${_proxy_c_green}✓ GUI Proxy (GSettings HTTP/HTTPS) set -> %s:%s (auth: %s)${_proxy_c_reset}\n" "$host" "$port" "$username"
        else
            gsettings set org.gnome.system.proxy.http use-authentication false 2>/dev/null
            gsettings set org.gnome.system.proxy.http authentication-user '' 2>/dev/null
            gsettings set org.gnome.system.proxy.http authentication-password '' 2>/dev/null
            printf "  ${_proxy_c_green}✓ GUI Proxy (GSettings HTTP/HTTPS) set -> %s:%s${_proxy_c_reset}\n" "$host" "$port"
        fi
    fi

    # Confirm the write really landed; some sessions expose the binary but
    # reject writes (e.g. no dconf backend), and a false ✓ is misleading.
    if [ "$(gsettings get org.gnome.system.proxy mode 2>/dev/null | tr -d "\"'\n")" != "manual" ]; then
        printf "  ${_proxy_c_red}✗ GUI Proxy (GSettings) could not be applied${_proxy_c_reset}\n"
        return 1
    fi
}

_proxy_gui_off() {
    if ! _proxy_gui_available; then
        printf "  ${_proxy_c_dim}- GUI (GSettings) skipped: proxy schema unavailable${_proxy_c_reset}\n"
        return 0
    fi
    gsettings set org.gnome.system.proxy mode 'none' 2>/dev/null
    _proxy_gui_clear_http
    _proxy_gui_clear_socks
    gsettings set org.gnome.system.proxy use-same-proxy true 2>/dev/null
    printf "  ${_proxy_c_yellow}✓ GUI Proxy (GSettings) cleared (mode: none)${_proxy_c_reset}\n"
}

# --- APT Layer ---
# Gate on the config directory itself: present on Debian/Ubuntu and on Termux
# ($PREFIX/etc/apt), absent on Arch and other non-apt systems.
_proxy_apt_available() {
    [ -d "$_proxy_apt_dir" ]
}

_proxy_apt_set() {
    if ! _proxy_apt_available; then
        return 0
    fi
    local target="$1"
    local apt_content="# Managed by proxy script\nAcquire::http::Proxy \"$target\";\nAcquire::https::Proxy \"$target\";\n"
    if [ -w "$_proxy_apt_dir" ]; then
        # Termux: the config dir belongs to the Termux user, so no root needed.
        if printf "%b" "$apt_content" > "$_proxy_apt_file"; then
            printf "  ${_proxy_c_green}✓ APT Proxy configured (%s)${_proxy_c_reset}\n" "$_proxy_apt_file"
        else
            printf "  ${_proxy_c_red}✗ Failed to configure APT proxy${_proxy_c_reset}\n"
            return 1
        fi
        return 0
    fi
    printf "Configuring APT proxy (requires sudo)...\n"
    if printf "%b" "$apt_content" | _proxy_root_cmd tee "$_proxy_apt_file" > /dev/null; then
        printf "  ${_proxy_c_green}✓ APT Proxy configured (%s)${_proxy_c_reset}\n" "$_proxy_apt_file"
    else
        printf "  ${_proxy_c_red}✗ Failed to configure APT proxy${_proxy_c_reset}\n"
        return 1
    fi
}

_proxy_apt_off() {
    if ! _proxy_apt_available; then
        return 0
    fi
    if [ -f "$_proxy_apt_file" ]; then
        if [ -w "$_proxy_apt_file" ] || [ -w "$_proxy_apt_dir" ]; then
            if rm -f "$_proxy_apt_file"; then
                printf "  ${_proxy_c_yellow}✓ APT Proxy removed (%s)${_proxy_c_reset}\n" "$_proxy_apt_file"
            else
                printf "  ${_proxy_c_red}✗ Failed to remove APT proxy${_proxy_c_reset}\n"
                return 1
            fi
        else
            printf "Removing APT proxy (requires sudo)...\n"
            if _proxy_root_cmd rm -f "$_proxy_apt_file"; then
                printf "  ${_proxy_c_yellow}✓ APT Proxy removed (%s)${_proxy_c_reset}\n" "$_proxy_apt_file"
            else
                printf "  ${_proxy_c_red}✗ Failed to remove APT proxy${_proxy_c_reset}\n"
                return 1
            fi
        fi
    else
        printf "  - APT Proxy already clear\n"
    fi
}

# --- systemd & Docker Layer ---
_proxy_docker_client_set() {
    local target="$1"
    mkdir -p "$(dirname "$_proxy_docker_config_file")"
    python3 -c "
import json, os
path = os.path.expanduser('$_proxy_docker_config_file')
data = {}
if os.path.isfile(path):
    try:
        with open(path, 'r') as f:
            data = json.load(f)
    except Exception:
        data = {}

if 'proxies' not in data:
    data['proxies'] = {}

data['proxies']['default'] = {
    'httpProxy': '$target',
    'httpsProxy': '$target',
    'noProxy': '$_proxy_default_no_proxy'
}

with open(path, 'w') as f:
    json.dump(data, f, indent=2)
"
    if [ $? -eq 0 ]; then
        printf "  ${_proxy_c_green}✓ Docker Client config updated (%s)${_proxy_c_reset}\n" "$_proxy_docker_config_file"
    else
        printf "  ${_proxy_c_red}✗ Failed to update Docker Client config${_proxy_c_reset}\n"
    fi
}

_proxy_docker_client_off() {
    if [ -f "$_proxy_docker_config_file" ]; then
        python3 -c "
import json, os
path = os.path.expanduser('$_proxy_docker_config_file')
if os.path.isfile(path):
    try:
        with open(path, 'r') as f:
            data = json.load(f)
        if 'proxies' in data and 'default' in data['proxies']:
            del data['proxies']['default']
            if not data['proxies']:
                del data['proxies']
            with open(path, 'w') as f:
                json.dump(data, f, indent=2)
    except Exception:
        pass
"
        printf "  ${_proxy_c_yellow}✓ Docker Client proxy config removed${_proxy_c_reset}\n"
    else
        printf "  - Docker Client config not present\n"
    fi
}

_proxy_docker_restart_prompt() {
    if systemctl is-active --quiet docker 2>/dev/null; then
        local jellyfin_was_running=0
        if [ "$(docker inspect -f '{{.State.Running}}' jellyfin 2>/dev/null)" = "true" ]; then
            jellyfin_was_running=1
        fi
        printf "Restarting Docker daemon (requires sudo)...\n"
        if _proxy_root_cmd systemctl restart docker; then
            printf "  ${_proxy_c_green}✓ Docker Daemon restarted${_proxy_c_reset}\n"
        else
            printf "  ${_proxy_c_yellow}! Docker Daemon restart skipped${_proxy_c_reset}\n"
            return 0
        fi
        if [ "$jellyfin_was_running" -eq 1 ]; then
            local i
            for i in $(seq 1 20); do
                docker info >/dev/null 2>&1 && break
                sleep 0.5
            done
            if docker start jellyfin >/dev/null 2>&1; then
                printf "  ${_proxy_c_green}✓ Jellyfin container restarted${_proxy_c_reset}\n"
            else
                printf "  ${_proxy_c_yellow}! Failed to restart Jellyfin container${_proxy_c_reset}\n"
            fi
        fi
    fi
}

_proxy_systemd_services_set() {
    local target="$1"
    if ! command -v systemctl >/dev/null 2>&1 && ! command -v docker >/dev/null 2>&1; then
        printf "  ${_proxy_c_dim}- systemd/docker skipped: not available${_proxy_c_reset}\n"
        return 0
    fi

    # 1. systemd user manager import
    if command -v systemctl >/dev/null 2>&1; then
        systemctl --user import-environment http_proxy https_proxy all_proxy no_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY 2>/dev/null
    fi

    # 2. Docker daemon systemd drop-in
    if command -v systemctl >/dev/null 2>&1 && [ -d "/etc/systemd/system" ]; then
        if ! _proxy_have_root; then
            printf "  ${_proxy_c_yellow}! Docker daemon proxy skipped: root access (sudo/tsu) not available${_proxy_c_reset}\n"
        else
            printf "Configuring Docker daemon proxy (requires sudo)...\n"
            _proxy_root_cmd mkdir -p "$_proxy_docker_systemd_dir"
            local daemon_conf="[Service]\nEnvironment=\"HTTP_PROXY=$target\"\nEnvironment=\"HTTPS_PROXY=$target\"\nEnvironment=\"NO_PROXY=$_proxy_default_no_proxy\"\n"
            if printf "%b" "$daemon_conf" | _proxy_root_cmd tee "$_proxy_docker_systemd_file" > /dev/null; then
                _proxy_root_cmd systemctl daemon-reload
                printf "  ${_proxy_c_green}✓ Docker Daemon proxy configured & daemon-reload completed${_proxy_c_reset}\n"
                _proxy_docker_restart_prompt
            else
                printf "  ${_proxy_c_red}✗ Failed to configure Docker Daemon proxy${_proxy_c_reset}\n"
            fi
        fi
    else
        printf "  - Docker daemon service not found, skipping daemon configuration.\n"
    fi

    # 3. Docker client config (only when docker is actually installed)
    if command -v docker >/dev/null 2>&1; then
        _proxy_docker_client_set "$target"
    fi
}

_proxy_systemd_services_off() {
    if ! command -v systemctl >/dev/null 2>&1 && ! command -v docker >/dev/null 2>&1; then
        printf "  ${_proxy_c_dim}- systemd/docker skipped: not available${_proxy_c_reset}\n"
        return 0
    fi

    # 1. Docker Daemon drop-in remove
    if [ -f "$_proxy_docker_systemd_file" ]; then
        printf "Removing Docker daemon proxy (requires sudo)...\n"
        if _proxy_root_cmd rm -f "$_proxy_docker_systemd_file"; then
            _proxy_root_cmd systemctl daemon-reload
            printf "  ${_proxy_c_yellow}✓ Docker Daemon proxy removed & daemon-reload completed${_proxy_c_reset}\n"
            _proxy_docker_restart_prompt
        else
            printf "  ${_proxy_c_red}✗ Failed to remove Docker Daemon proxy${_proxy_c_reset}\n"
        fi
    else
        printf "  - Docker Daemon proxy already clear\n"
    fi

    # 2. Docker Client config remove
    if command -v docker >/dev/null 2>&1; then
        _proxy_docker_client_off
    fi

    # 3. systemd user manager unset
    if command -v systemctl >/dev/null 2>&1; then
        systemctl --user unset-environment http_proxy https_proxy all_proxy no_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY 2>/dev/null
    fi
}

# --- Status Dashboard ---
_proxy_status() {
    printf "${_proxy_c_cyan}=== Proxy Status Dashboard ===${_proxy_c_reset}\n\n"
    
    # 1. CLI (Shell & Git)
    printf "${_proxy_c_blue}[CLI Environment (Shell, NPM, Git)]${_proxy_c_reset}\n"
    if [ -n "$http_proxy" ] || [ -n "$HTTP_PROXY" ] || [ -n "$all_proxy" ] || [ -n "$ALL_PROXY" ]; then
        printf "  ${_proxy_c_green}● Status      : ON${_proxy_c_reset}\n"
        printf "    http_proxy  : %s\n" "${http_proxy:-not set}"
        printf "    https_proxy : %s\n" "${https_proxy:-not set}"
        printf "    all_proxy   : %s\n" "${all_proxy:-not set}"
        printf "    no_proxy    : %s\n" "${no_proxy:-not set}"
    else
        printf "  ${_proxy_c_yellow}○ Status      : OFF${_proxy_c_reset}\n"
    fi
    if [ -f "$_proxy_state_file" ]; then
        printf "    State File  : %s\n" "$(cat "$_proxy_state_file" 2>/dev/null)"
    fi
    if [ -n "$GIT_SSH_COMMAND" ]; then
        printf "    GIT_SSH_CMD : %s\n" "$GIT_SSH_COMMAND"
    elif command -v git >/dev/null 2>&1; then
        local git_ssh_p
        git_ssh_p="$(git config --global core.sshCommand 2>/dev/null)"
        if [ -n "$git_ssh_p" ]; then
            printf "    Git SSH Cmd : %s\n" "$git_ssh_p"
        fi
    fi

    # 2. NPM
    if command -v npm >/dev/null 2>&1 || [ -f "$_proxy_npmrc" ]; then
        local npm_p
        npm_p="$(_proxy_npmrc_get proxy 2>/dev/null)"
        if [ -n "$npm_p" ]; then
            printf "    NPM Proxy   : %s\n" "$npm_p"
        fi
    fi

    # 3. GUI (GSettings)
    if _proxy_gui_available; then
        printf "\n${_proxy_c_blue}[GUI Desktop (GSettings)]${_proxy_c_reset}\n"
        local g_mode
        g_mode="$(gsettings get org.gnome.system.proxy mode 2>/dev/null | tr -d \"\'\")"
        if [ "$g_mode" = "manual" ]; then
            local g_http_h g_http_p g_socks_h g_socks_p
            g_http_h="$(gsettings get org.gnome.system.proxy.http host 2>/dev/null | tr -d \"\'\")"
            g_http_p="$(gsettings get org.gnome.system.proxy.http port 2>/dev/null)"
            g_socks_h="$(gsettings get org.gnome.system.proxy.socks host 2>/dev/null | tr -d \"\'\")"
            g_socks_p="$(gsettings get org.gnome.system.proxy.socks port 2>/dev/null)"
            printf "  ${_proxy_c_green}● Status      : ON (mode: manual)${_proxy_c_reset}\n"
            if [ -n "$g_http_h" ] && [ "$g_http_p" != "0" ]; then
                printf "    HTTP/HTTPS  : %s:%s\n" "$g_http_h" "$g_http_p"
            fi
            if [ -n "$g_socks_h" ] && [ "$g_socks_p" != "0" ]; then
                printf "    SOCKS       : %s:%s\n" "$g_socks_h" "$g_socks_p"
            fi
        else
            printf "  ${_proxy_c_yellow}○ Status      : OFF (mode: %s)${_proxy_c_reset}\n" "${g_mode:-none}"
        fi
    else
        printf "\n${_proxy_c_blue}[GUI Desktop (GSettings)]${_proxy_c_reset}\n"
        printf "  ${_proxy_c_dim}⚠ Skipped     : proxy schema unavailable${_proxy_c_reset}\n"
    fi

    # 4. systemd & Docker Daemon
    printf "\n${_proxy_c_blue}[systemd (Docker Daemon & Services)]${_proxy_c_reset}\n"
    if ! command -v systemctl >/dev/null 2>&1 && ! command -v docker >/dev/null 2>&1; then
        printf "  ${_proxy_c_dim}⚠ Skipped     : systemd/docker not present${_proxy_c_reset}\n"
    else
        if [ -f "$_proxy_docker_systemd_file" ]; then
            printf "  ${_proxy_c_green}● Status      : Configured (%s)${_proxy_c_reset}\n" "$_proxy_docker_systemd_file"
            sed 's/^/    /' "$_proxy_docker_systemd_file"
        else
            printf "  ${_proxy_c_yellow}○ Status      : Not Configured${_proxy_c_reset}\n"
        fi
        if command -v docker >/dev/null 2>&1 && [ -f "$_proxy_docker_config_file" ]; then
            local docker_p
            docker_p=$(python3 -c "
import json, os
try:
    with open(os.path.expanduser('$_proxy_docker_config_file')) as f:
        d = json.load(f)
        p = d.get('proxies', {}).get('default', {})
        if p:
            print(p.get('httpProxy', 'configured'))
except Exception:
    pass
" 2>/dev/null)
            if [ -n "$docker_p" ]; then
                printf "    Docker Client: ON (%s)\n" "$docker_p"
            fi
        fi
    fi

    # 5. APT / Termux pkg
    if _proxy_apt_available; then
        if _proxy_is_termux; then
            printf "\n${_proxy_c_blue}[APT Package Manager (Termux pkg)]${_proxy_c_reset}\n"
        else
            printf "\n${_proxy_c_blue}[APT Package Manager]${_proxy_c_reset}\n"
        fi
        if [ -f "$_proxy_apt_file" ]; then
            printf "  ${_proxy_c_green}● Status      : Configured (%s)${_proxy_c_reset}\n" "$_proxy_apt_file"
            sed 's/^/    /' "$_proxy_apt_file"
        else
            printf "  ${_proxy_c_yellow}○ Status      : Not Configured${_proxy_c_reset}\n"
        fi
    fi
    printf "\n"
}

px() {
    local target_cli=0
    local target_gui=0
    local target_systemd=0
    local is_deep=0
    local is_off=0
    local is_status=0
    local target_arg=""

    local is_check=0
    local is_check_json=0
    local is_next=0

    for arg in "$@"; do
        case "$arg" in
            -h|--help|help)
                _proxy_help
                return 0
                ;;
            -q|--quick|quick)
                is_deep=0
                ;;
            -d|--deep|deep|-a|--all|all)
                is_deep=1
                ;;
            check|test)
                is_check=1
                ;;
            --json)
                is_check_json=1
                ;;
            next|rotate)
                is_next=1
                ;;
            off|clear|disable)
                is_off=1
                ;;
            status|show)
                is_status=1
                ;;
            *)
                target_arg="$arg"
                ;;
        esac
    done

    if [ "$is_check" -eq 1 ]; then
        if [ "$is_check_json" -eq 1 ]; then
            _proxy_check_all --json
        else
            _proxy_check_all
        fi
        return $?
    fi

    # Default (and --quick): CLI + GUI only. --deep/--all: add systemd/Docker + APT.
    if [ "$is_deep" -eq 1 ]; then
        target_cli=1
        target_gui=1
        target_systemd=1
    else
        target_cli=1
        target_gui=1
    fi

    if [ "$is_status" -eq 1 ]; then
        _proxy_status
        return 0
    fi

    if [ "$is_next" -eq 1 ]; then
        printf "${_proxy_c_cyan}Finding next healthy proxy...${_proxy_c_reset}\n"
        local next_p
        next_p=$(_proxy_rotate_next)
        if [ -z "$next_p" ]; then
            printf "${_proxy_c_red}✗ No healthy working proxies found!${_proxy_c_reset}\n"
            return 1
        fi
        printf "${_proxy_c_green}● Switching to healthy proxy -> %s${_proxy_c_reset}\n" "$next_p"
        if [ "$target_cli" -eq 1 ]; then
            _proxy_cli_set "$next_p"
        fi
        if [ "$target_gui" -eq 1 ]; then
            _proxy_gui_set "$next_p"
        fi
        if [ "$target_systemd" -eq 1 ]; then
            _proxy_systemd_services_set "$next_p"
            _proxy_apt_set "$next_p"
        fi
        return 0
    fi

    if [ "$is_off" -eq 1 ]; then
        printf "${_proxy_c_cyan}Turning Proxy OFF...${_proxy_c_reset}\n"
        if [ "$target_cli" -eq 1 ]; then
            _proxy_cli_off
        fi
        if [ "$target_gui" -eq 1 ]; then
            _proxy_gui_off
        fi
        if [ "$target_systemd" -eq 1 ]; then
            _proxy_apt_off
            _proxy_systemd_services_off
        fi
        return 0
    fi

    if [ -n "$target_arg" ]; then
        local normalized
        normalized=$(_proxy_normalize "$target_arg")
        if [ -z "$normalized" ]; then
            printf "Invalid proxy argument.\n"
            return 1
        fi

        printf "${_proxy_c_cyan}● Applying Proxy -> %s${_proxy_c_reset}\n" "$normalized"
        if [ "$target_cli" -eq 1 ]; then
            _proxy_cli_set "$normalized"
        fi
        if [ "$target_gui" -eq 1 ]; then
            _proxy_gui_set "$normalized"
        fi
        if [ "$target_systemd" -eq 1 ]; then
            _proxy_systemd_services_set "$normalized"
            _proxy_apt_set "$normalized"
        fi
        return 0
    fi

    # Interactive Mode
    printf "${_proxy_c_cyan}Current Status:${_proxy_c_reset}\n"
    _proxy_status

    printf "${_proxy_c_cyan}Select Target Mode:${_proxy_c_reset}\n"
    printf "  [1] Quick  (CLI + GUI, no sudo) [Default]\n"
    printf "  [2] Deep   (CLI + GUI + systemd/Docker + APT)\n"

    local mode_choice
    read -r -p "Mode [default: 1]: " mode_choice
    target_cli=0
    target_gui=0
    target_systemd=0

    case "$mode_choice" in
        2|d|deep|all)
            target_cli=1
            target_gui=1
            target_systemd=1
            ;;
        *)
            target_cli=1
            target_gui=1
            ;;
    esac

    printf "\n${_proxy_c_cyan}Select Proxy Preset or Action:${_proxy_c_reset}\n"
    printf "  [0] Turn proxy OFF\n"

    # Concurrently check port status and internet connectivity for interactive menu
    python3 -c "
import urllib.request, socket, sys
from concurrent.futures import ThreadPoolExecutor

presets = [
$([ -n "$_proxy_default_presets" ] && for p in "${_proxy_default_presets[@]}"; do echo "    \"$p\","; done)
]

def check(entry):
    parts = entry.split('|')
    url = parts[0]
    desc = parts[1] if len(parts) > 1 else ''
    raw = url.split('://', 1)[-1].split('/')[0]
    host, port_str = raw.rsplit(':', 1) if ':' in raw else (raw, '8080')
    port = int(port_str)

    port_open = False
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(0.15)
    try:
        s.connect((host, port))
        s.close()
        port_open = True
    except Exception:
        pass

    net_ok = False
    if port_open:
        p_url = url.replace('socks5h://', 'socks5://')
        h = urllib.request.ProxyHandler({'http': p_url, 'https': p_url})
        op = urllib.request.build_opener(h)
        try:
            req = urllib.request.Request('https://cp.cloudflare.com/', headers={'User-Agent': 'curl/8.0'})
            with op.open(req, timeout=1.2) as r:
                if r.status in (200, 204):
                    net_ok = True
        except Exception:
            pass
    return (desc, url, port_open, net_ok)

with ThreadPoolExecutor(max_workers=len(presets) or 1) as ex:
    results = list(ex.map(check, presets))

c_green = '\033[32m'
c_red = '\033[31m'
c_dim = '\033[90m'
c_reset = '\033[0m'

for idx, (desc, url, port_open, net_ok) in enumerate(results, 1):
    p_dot = f'{c_green}●{c_reset}' if port_open else f'{c_dim}○{c_reset}'
    n_dot = f'{c_green}●{c_reset}' if net_ok else (f'{c_red}✗{c_reset}' if port_open else f'{c_dim}○{c_reset}')
    badge = f'{p_dot} port {n_dot} net'
    if desc:
        print(f'  [{idx}] {badge}  {desc:<18} {c_dim}-> {url}{c_reset}')
    else:
        print(f'  [{idx}] {badge}  {url}')
"
    printf "  [c] Enter custom address / port\n"
    printf "  [q] Cancel / Quit\n\n"

    local choice
    read -r -p "Choice [default: 1]: " choice
    if [ -z "$choice" ]; then
        choice=1
    fi

    local selected_target=""
    case "$choice" in
        0|off)
            if [ "$target_cli" -eq 1 ]; then
                _proxy_cli_off
            fi
            if [ "$target_gui" -eq 1 ]; then
                _proxy_gui_off
            fi
            if [ "$target_systemd" -eq 1 ]; then
                _proxy_apt_off
                _proxy_systemd_services_off
            fi
            return 0
            ;;
        q|quit|exit)
            return 0
            ;;
        c|custom)
            local custom_input
            read -r -p "Enter proxy address, port, or alias (e.g. 10810, pattn, firefox): " custom_input
            if [ -n "$custom_input" ]; then
                selected_target=$(_proxy_normalize "$custom_input")
            else
                printf "No input provided.\n"
                return 1
            fi
            ;;
        [1-9]|[1-9][0-9])
            if [ "$choice" -ge 1 ] && [ "$choice" -le "${#_proxy_default_presets[@]}" ]; then
                local arr_idx=$((choice - 1))
                selected_target="$(_proxy_preset_url "${_proxy_default_presets[$arr_idx]}")"
            else
                selected_target=$(_proxy_normalize "$choice")
            fi
            ;;
        *)
            selected_target=$(_proxy_normalize "$choice")
            ;;
    esac

    if [ -n "$selected_target" ]; then
        printf "${_proxy_c_cyan}● Applying Proxy -> %s${_proxy_c_reset}\n" "$selected_target"
        if [ "$target_cli" -eq 1 ]; then
            _proxy_cli_set "$selected_target"
        fi
        if [ "$target_gui" -eq 1 ]; then
            _proxy_gui_set "$selected_target"
        fi
        if [ "$target_systemd" -eq 1 ]; then
            _proxy_systemd_services_set "$selected_target"
            _proxy_apt_set "$selected_target"
        fi
    fi
}

# Run a command with proxy (current proxy if set, or fallback to first preset)
withproxy() {
    if [ $# -eq 0 ]; then
        printf "Usage: withproxy <command> [args...]\n" >&2
        return 1
    fi

    local target_p=""
    if [ -n "$http_proxy" ]; then
        target_p="$http_proxy"
    elif [ -n "$HTTP_PROXY" ]; then
        target_p="$HTTP_PROXY"
    elif [ -n "$all_proxy" ]; then
        target_p="$all_proxy"
    elif [ -n "$ALL_PROXY" ]; then
        target_p="$ALL_PROXY"
    elif [ -s "$_proxy_state_file" ]; then
        target_p="$(cat "$_proxy_state_file" 2>/dev/null)"
    elif [ -s "$_proxy_last_used_file" ]; then
        target_p="$(cat "$_proxy_last_used_file" 2>/dev/null)"
    fi

    if [ -z "$target_p" ]; then
        target_p="$(_proxy_preset_url "${_proxy_default_presets[0]}")"
    fi

    local git_ssh_cmd=""
    local -a w_parsed=()
    mapfile -t w_parsed < <(_proxy_parse_url "$target_p")
    local w_scheme="${w_parsed[0]:-}" w_host="${w_parsed[1]:-}" w_port="${w_parsed[2]:-}"
    if [ -n "$w_host" ] && [ -n "$w_port" ] && command -v socat >/dev/null 2>&1; then
        local w_socks="SOCKS5"
        if echo "$w_scheme" | grep -q "socks5h"; then
            w_socks="SOCKS5"
        fi
        git_ssh_cmd="ssh -o ProxyCommand='socat - ${w_socks}:${w_host}:%h:%p,socksport=${w_port}'"
    fi

    if [ -n "$git_ssh_cmd" ]; then
        env http_proxy="$target_p" https_proxy="$target_p" \
            HTTP_PROXY="$target_p" HTTPS_PROXY="$target_p" \
            all_proxy="$target_p" ALL_PROXY="$target_p" \
            no_proxy="${no_proxy:-$_proxy_default_no_proxy}" \
            NO_PROXY="${NO_PROXY:-$_proxy_default_no_proxy}" \
            GIT_SSH_COMMAND="$git_ssh_cmd" "$@"
    else
        env http_proxy="$target_p" https_proxy="$target_p" \
            HTTP_PROXY="$target_p" HTTPS_PROXY="$target_p" \
            all_proxy="$target_p" ALL_PROXY="$target_p" \
            no_proxy="${no_proxy:-$_proxy_default_no_proxy}" \
            NO_PROXY="${NO_PROXY:-$_proxy_default_no_proxy}" "$@"
    fi
}

# Run any command without proxy environment variables
noproxy() {
    if [ $# -eq 0 ]; then
        printf "Usage: noproxy <command> [args...]\n" >&2
        return 1
    fi
    env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
        -u all_proxy -u ALL_PROXY -u ftp_proxy -u FTP_PROXY \
        -u rsync_proxy -u RSYNC_PROXY -u no_proxy -u NO_PROXY \
        -u GIT_SSH_COMMAND "$@"
}

# Auto-load saved persistent proxy if state file exists.
# Skipped in throwaway child shells (e.g. the fish wrapper), where exports
# cannot propagate back and would only cost extra git/process spawns.
if [ "${PX_CHILD:-0}" != "1" ] && [ -s "$_proxy_state_file" ]; then
    _proxy_saved_val="$(cat "$_proxy_state_file" 2>/dev/null)"
    if [ -n "$_proxy_saved_val" ]; then
        export http_proxy="$_proxy_saved_val"
        export https_proxy="$_proxy_saved_val"
        export HTTP_PROXY="$_proxy_saved_val"
        export HTTPS_PROXY="$_proxy_saved_val"
        export all_proxy="$_proxy_saved_val"
        export ALL_PROXY="$_proxy_saved_val"
        export no_proxy="${no_proxy:-$_proxy_default_no_proxy}"
        export NO_PROXY="${NO_PROXY:-$_proxy_default_no_proxy}"
        _proxy_git_ssh_set "$_proxy_saved_val" >/dev/null 2>&1
    fi
fi
