#!/usr/bin/env bash
# ==============================================================================
# phone-fingerprint.sh
# Phone fingerprint unlock for Omarchy's unreal.lock and sudo approval
# (method 1: PAM + SSH + Termux:API `termux-fingerprint`).
#
# Installs (root-owned):
#   /etc/pam.d/unreal-lock-phone
#   /usr/local/libexec/unreal-phone-fingerprint
#   /etc/unreal-phone-fingerprint/known_hosts   (pinned phone host keys)
#   managed phone-first block in /etc/pam.d/sudo (password fallback)
#   /etc/unreal-phone-fingerprint-sudo/sudo.pam.orig (sudo PAM backup)
#
# The phone-side prompt helper lives in chezmoi:
#   ~/.config/scripts/termux-fingerprint-unlock.sh  (cm sync -> s24)
#
# Usage: phone-fingerprint.sh [install|uninstall|status]
# Removable with: cm patch phone-fingerprint uninstall
# ==============================================================================
set -uo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

ACTION="${1:-install}"

PAM_FILE="/etc/pam.d/unreal-lock-phone"
HELPER="/usr/local/libexec/unreal-phone-fingerprint"
CONF_DIR="/etc/unreal-phone-fingerprint"
KNOWN_HOSTS="$CONF_DIR/known_hosts"
PAM_SUDO="/etc/pam.d/sudo"
SUDO_STATE_DIR="/etc/unreal-phone-fingerprint-sudo"
SUDO_BACKUP="$SUDO_STATE_DIR/sudo.pam.orig"
SUDO_BEGIN_MARK="# >>> unreal-phone-fingerprint >>>"
SUDO_END_MARK="# <<< unreal-phone-fingerprint <<<"
PHONE_USER="u0_a528"
PHONE_PORT="8022"
PHONE_IPS=(192.168.0.101 192.168.100.101 192.168.1.101 172.20.0.101 10.50.0.101 100.102.24.24)
TARGET_UID="${PKEXEC_UID:-${SUDO_UID:-$(id -u)}}"
TARGET_USER="$(getent passwd "$TARGET_UID" 2>/dev/null | cut -d: -f1)"
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
    TARGET_USER="${SUDO_USER:-unreal}"
fi
TARGET_HOME="$(getent passwd "$TARGET_USER" 2>/dev/null | cut -d: -f6)"
TARGET_HOME="${TARGET_HOME:-/home/unreal}"

require_root() {
    if [[ $EUID -eq 0 ]]; then
        return 0
    fi
    echo -e "${BLUE}→ This patch needs root; re-running with sudo...${NC}"
    exec sudo -- "$0" "$@"
}

write_helper() {
    install -d -m 0755 "$(dirname "$HELPER")"
    cat > "$HELPER" <<'EOF'
#!/bin/bash -p
# Installed by chezmoi patch phone-fingerprint.sh (unreal.lock + sudo phone auth).
# Called by pam_exec; exits 0 only when the phone's fingerprint prompt succeeds.
set -u
umask 077

PATH=/usr/bin:/bin
export PATH
unset LD_PRELOAD LD_LIBRARY_PATH LD_AUDIT LD_BIND_NOW \
      BASH_ENV ENV CDPATH GLOBIGNORE IFS \
      SSH_AUTH_SOCK SSH_AGENT_PID SSH_ASKPASS DISPLAY WAYLAND_DISPLAY \
      XAUTHORITY XDG_RUNTIME_DIR

HOME_DIR="__TARGET_HOME__"
TARGET_USER="__TARGET_USER__"
KNOWN_HOSTS="/etc/unreal-phone-fingerprint/known_hosts"
PHONE_PORT="8022"
PHONE_USER="u0_a528"
KEY="$HOME_DIR/.ssh/id_ed25519"
PHONE_SCRIPT="/data/data/com.termux/files/usr/bin/sh /data/data/com.termux/files/home/.config/scripts/termux-fingerprint-unlock.sh"

# Only authenticate the local account the phone/key belongs to; another local
# user must not be able to approve their own sudo with this phone.
if [[ -n "${PAM_USER:-}" && "$PAM_USER" != "$TARGET_USER" ]]; then
    exit 1
fi

MODE="${1:-lock}"
case "$MODE" in
    sudo)
        SSH_TIMEOUT=22
        CONNECT_TIMEOUT=2
        REMOTE_CMD="$PHONE_SCRIPT 'Approve sudo' 'Touch the sensor to run sudo' 'Cancel' 1"
        ;;
    *)
        SSH_TIMEOUT=55
        CONNECT_TIMEOUT=2
        REMOTE_CMD="$PHONE_SCRIPT"
        ;;
esac

[[ -r "$KEY" && -r "$KNOWN_HOSTS" ]] || exit 1

profile="$(/usr/bin/tr -d '[:space:]' < "$HOME_DIR/.config/name" 2>/dev/null || true)"
case "$profile" in
    work) hosts=(192.168.1.101 172.20.0.101 192.168.100.101 10.50.0.101 100.102.24.24 192.168.0.101) ;;
    home) hosts=(192.168.0.101 192.168.100.101 10.50.0.101 100.102.24.24 192.168.1.101 172.20.0.101) ;;
    *)    hosts=(192.168.0.101 192.168.100.101 192.168.1.101 172.20.0.101 10.50.0.101 100.102.24.24) ;;
esac

# Find a reachable endpoint with a quick parallel TCP probe. Trying SSH routes
# one by one cost ~2s per dead network before reaching a live one.
probe_dir="$(/usr/bin/mktemp -d 2>/dev/null || true)"
[[ -n "$probe_dir" ]] || exit 1
for ip in "${hosts[@]}"; do
    (
        if /usr/bin/timeout 1 /usr/bin/bash -c "exec 3<>/dev/tcp/$ip/$PHONE_PORT" >/dev/null 2>&1; then
            : > "$probe_dir/$ip" 2>/dev/null || true
        fi
    ) &
done

reachable=()
tries=0
while [[ $tries -lt 22 ]]; do
    for ip in "${hosts[@]}"; do
        if [[ -e "$probe_dir/$ip" ]]; then
            reachable+=("$ip")
        fi
    done
    [[ ${#reachable[@]} -gt 0 ]] && break
    /usr/bin/sleep 0.05 2>/dev/null || /usr/bin/sleep 1
    tries=$((tries + 1))
done
/usr/bin/rm -rf "$probe_dir" 2>/dev/null || true
[[ ${#reachable[@]} -gt 0 ]] || exit 1

for ip in "${reachable[@]}"; do
    /usr/bin/timeout "$SSH_TIMEOUT" /usr/bin/ssh -F /dev/null -T \
        -o BatchMode=yes \
        -o IdentitiesOnly=yes \
        -o IdentityAgent=none \
        -o PreferredAuthentications=publickey \
        -o PasswordAuthentication=no \
        -o KbdInteractiveAuthentication=no \
        -o StrictHostKeyChecking=yes \
        -o UserKnownHostsFile="$KNOWN_HOSTS" \
        -o GlobalKnownHostsFile=/dev/null \
        -o CheckHostIP=no \
        -o ControlMaster=no \
        -o ControlPath=none \
        -o ConnectTimeout="$CONNECT_TIMEOUT" \
        -o ServerAliveInterval=2 \
        -o ServerAliveCountMax=2 \
        -o LogLevel=ERROR \
        -i "$KEY" \
        -p "$PHONE_PORT" \
        "$PHONE_USER@$ip" "$REMOTE_CMD" >/dev/null 2>&1
    rc=$?
    if [[ $rc -eq 0 ]]; then
        exit 0
    fi
    # 255 = could not reach/authenticate this route; try the next one.
    # Anything else means the phone answered (fingerprint failed, cancelled,
    # timed out, or the remote helper is missing): do not prompt on another
    # route.
    if [[ $rc -ne 255 ]]; then
        exit 1
    fi
done

exit 1
EOF
    sed -i -e "s|__TARGET_HOME__|${TARGET_HOME}|g" -e "s|__TARGET_USER__|${TARGET_USER}|g" "$HELPER"
    chown root:root "$HELPER"
    chmod 0755 "$HELPER"
}

write_pam() {
    cat > "$PAM_FILE" <<'EOF'
#%PAM-1.0
# Phone fingerprint unlock for unreal.lock (installed by cm patch phone-fingerprint)
auth       required                    pam_exec.so quiet quiet_log /usr/local/libexec/unreal-phone-fingerprint
EOF
    chown root:root "$PAM_FILE"
    chmod 0644 "$PAM_FILE"
}

refresh_known_hosts() {
    install -d -m 0755 "$CONF_DIR"
    chown root:root "$CONF_DIR"
    local tmp scanned=0 ip out keypath="$TARGET_HOME/.ssh/known_hosts"
    local ref_ip="" ref_keys="" line keydata
    tmp="$(mktemp)"
    if [[ -f "$KNOWN_HOSTS" ]]; then
        cat "$KNOWN_HOSTS" > "$tmp"
    fi
    for ip in "${PHONE_IPS[@]}"; do
        out="$(ssh-keyscan -T 2 -p "$PHONE_PORT" "$ip" 2>/dev/null | grep -v '^#' || true)"
        if [[ -n "$out" ]]; then
            # Replace stale pinned keys for this endpoint with the fresh scan.
            grep -vF "[$ip]:$PHONE_PORT " "$tmp" > "$tmp.new" 2>/dev/null || true
            mv "$tmp.new" "$tmp"
            printf '%s\n' "$out" >> "$tmp"
            scanned=$((scanned + 1))
            if [[ -z "$ref_ip" ]]; then
                ref_ip="$ip"
                ref_keys="$out"
            fi
        elif [[ -r "$keypath" ]]; then
            # Phone is not reachable on this endpoint right now; borrow the
            # already-trusted key from the user's known_hosts if present.
            out="$(ssh-keygen -F "[$ip]:$PHONE_PORT" -f "$keypath" 2>/dev/null | grep -v '^#' || true)"
            if [[ -n "$out" ]]; then
                grep -vF "[$ip]:$PHONE_PORT " "$tmp" > "$tmp.new" 2>/dev/null || true
                mv "$tmp.new" "$tmp"
                printf '%s\n' "$out" >> "$tmp"
            fi
        fi
    done
    # All s24-* aliases are the same phone: copy the freshly scanned host key
    # to endpoints that are unreachable from this network (e.g. the work LAN
    # while at home), so a later lock attempt there still verifies strictly.
    if [[ -n "$ref_keys" ]]; then
        while IFS= read -r line; do
            [[ -n "$line" ]] || continue
            keydata="${line#* }"
            for ip in "${PHONE_IPS[@]}"; do
                if ! grep -qF "[$ip]:$PHONE_PORT " "$tmp"; then
                    printf '[%s]:%s %s\n' "$ip" "$PHONE_PORT" "$keydata" >> "$tmp"
                fi
            done
        done <<< "$ref_keys"
    fi
    if [[ -s "$tmp" ]]; then
        sort -u "$tmp" > "$KNOWN_HOSTS"
        chown root:root "$KNOWN_HOSTS"
        chmod 0644 "$KNOWN_HOSTS"
    else
        echo -e "${YELLOW}!${NC} no phone host key reachable right now; reconnect the phone and re-run install"
    fi
    if [[ $scanned -gt 0 ]]; then
        echo -e "${GREEN}✓${NC} pinned phone host keys ($scanned endpoint(s) scanned, ${#PHONE_IPS[@]} endpoint(s) covered)"
    fi
    rm -f "$tmp" "$tmp.new"
}

strip_sudo_block() {
    awk -v b="$SUDO_BEGIN_MARK" -v e="$SUDO_END_MARK" '
        $0 == b { skip = 1; next }
        skip { if ($0 == e) skip = 0; next }
        { print }
    ' "$1"
}

write_patched_sudo_pam() {
    local tmp block
    tmp="$(mktemp)"
    block="$(mktemp)"

    cat > "$block" <<EOF
$SUDO_BEGIN_MARK
# Phone fingerprint approval for sudo (managed by cm patch phone-fingerprint)
auth       sufficient                  pam_exec.so quiet quiet_log $HELPER sudo
$SUDO_END_MARK
EOF

    strip_sudo_block "$PAM_SUDO" | awk -v blockfile="$block" '
        !inserted && $0 ~ /^[[:space:]]*auth[[:space:]]/ {
            while ((getline line < blockfile) > 0) print line
            close(blockfile)
            inserted = 1
        }
        { print }
        END {
            if (!inserted) {
                while ((getline line < blockfile) > 0) print line
                close(blockfile)
            }
        }
    ' > "$tmp"

    if ! grep -qF "$SUDO_BEGIN_MARK" "$tmp"; then
        echo -e "${RED}✗ Could not update $PAM_SUDO (managed block missing from result)${NC}"
        rm -f "$tmp" "$block"
        return 1
    fi

    chown root:root "$tmp"
    chmod 0644 "$tmp"
    mv "$tmp" "$PAM_SUDO"
    rm -f "$block"
}

install_sudo_hook() {
    if [[ ! -f "$PAM_SUDO" ]]; then
        echo -e "${RED}✗ $PAM_SUDO not found${NC}"
        return 1
    fi

    install -d -m 0755 "$SUDO_STATE_DIR"
    chown root:root "$SUDO_STATE_DIR"

    if ! grep -qF "$SUDO_BEGIN_MARK" "$PAM_SUDO"; then
        cp -a "$PAM_SUDO" "$SUDO_BACKUP"
        chown root:root "$SUDO_BACKUP"
        chmod 0644 "$SUDO_BACKUP"
    fi

    if ! write_patched_sudo_pam; then
        return 1
    fi
    echo -e "${GREEN}✓${NC} $PAM_SUDO (phone first, password fallback)"
}

uninstall_sudo_hook() {
    if [[ -f "$PAM_SUDO" ]] && grep -qF "$SUDO_BEGIN_MARK" "$PAM_SUDO"; then
        local tmp
        tmp="$(mktemp)"
        strip_sudo_block "$PAM_SUDO" > "$tmp"
        chown root:root "$tmp"
        chmod 0644 "$tmp"
        mv "$tmp" "$PAM_SUDO"
        echo -e "${GREEN}✓${NC} removed managed block from $PAM_SUDO"
    else
        echo "  managed block not found in $PAM_SUDO (nothing to remove)"
    fi
    rm -rf "$SUDO_STATE_DIR"
    echo -e "${GREEN}✓${NC} removed $SUDO_STATE_DIR"
}

install_patch() {
    require_root "$@"

    if [[ ! -f "$TARGET_HOME/.config/scripts/termux-fingerprint-unlock.sh" ]]; then
        echo -e "${YELLOW}!${NC} phone helper not found at $TARGET_HOME/.config/scripts/termux-fingerprint-unlock.sh"
        echo "  Run 'chezmoi apply' (and 'cm sync s24' + apply on the phone) first."
    fi

    echo -e "${BLUE}→ Installing phone fingerprint PAM helper...${NC}"
    write_helper || return 1
    echo -e "${GREEN}✓${NC} $HELPER"

    write_pam || return 1
    echo -e "${GREEN}✓${NC} $PAM_FILE"

    refresh_known_hosts
    install_sudo_hook || return 1

    echo -e "${GREEN}✓ Phone fingerprint unlock (lock screen + sudo) is ready.${NC}"
    echo "  Lock screen: tap the fingerprint icon, press F1, or press Enter on an empty field."
    echo "  sudo: run it normally; approve the prompt on your phone."
    echo "  Fallback: your normal password still works."
}

uninstall_patch() {
    require_root "$@"

    echo -e "${BLUE}→ Removing phone fingerprint unlock and sudo approval...${NC}"
    uninstall_sudo_hook
    rm -f "$PAM_FILE"
    rm -f "$HELPER"
    rm -rf "$CONF_DIR"
    echo -e "${GREEN}✓${NC} removed $PAM_FILE, $HELPER, $CONF_DIR"
    echo "  The lock screen hides the phone fingerprint icon automatically."
    echo "  sudo now uses password authentication only."
}

status() {
    local rc=0
    echo -e "${BLUE}Phone fingerprint unlock (unreal.lock + sudo)${NC}"

    if [[ -f "$PAM_FILE" ]]; then
        echo -e "  ${GREEN}✓${NC} $PAM_FILE"
    else
        echo -e "  ${RED}✗${NC} $PAM_FILE missing"
        rc=1
    fi

    if [[ -x "$HELPER" ]]; then
        echo -e "  ${GREEN}✓${NC} $HELPER"
    else
        echo -e "  ${RED}✗${NC} $HELPER missing"
        rc=1
    fi

    if [[ -s "$KNOWN_HOSTS" ]]; then
        echo -e "  ${GREEN}✓${NC} $KNOWN_HOSTS ($(grep -c . "$KNOWN_HOSTS") key line(s))"
    else
        echo -e "  ${RED}✗${NC} $KNOWN_HOSTS missing/empty"
        rc=1
    fi

    local phone_script="$TARGET_HOME/.config/scripts/termux-fingerprint-unlock.sh"
    if [[ -x "$phone_script" ]]; then
        echo -e "  ${GREEN}✓${NC} $phone_script"
    else
        echo -e "  ${YELLOW}!${NC} $phone_script not applied yet (run: chezmoi apply)"
    fi

    if [[ -r "$TARGET_HOME/.ssh/id_ed25519" ]]; then
        echo -e "  ${GREEN}✓${NC} SSH key $TARGET_HOME/.ssh/id_ed25519"
    else
        echo -e "  ${RED}✗${NC} SSH key $TARGET_HOME/.ssh/id_ed25519 not readable"
        rc=1
    fi

    if [[ -f "$PAM_SUDO" ]]; then
        if grep -qF "$SUDO_BEGIN_MARK" "$PAM_SUDO"; then
            if grep -qF -- "$HELPER sudo" "$PAM_SUDO"; then
                echo -e "  ${GREEN}✓${NC} $PAM_SUDO hooked (phone first, password fallback)"
            else
                echo -e "  ${YELLOW}!${NC} $PAM_SUDO has a stale managed block (re-run: cm patch phone-fingerprint)"
                rc=1
            fi
        else
            echo -e "  ${RED}✗${NC} $PAM_SUDO not hooked"
            rc=1
        fi
    else
        echo -e "  ${RED}✗${NC} $PAM_SUDO missing"
        rc=1
    fi

    return "$rc"
}

case "$ACTION" in
    install|apply)           install_patch "$@" ;;
    uninstall|revert|remove) uninstall_patch "$@" ;;
    status|check)            status ;;
    *)
        echo "Usage: $0 [install|uninstall|status]"
        echo "  install   : install helper, lock PAM service, pinned host keys and sudo hook (default)"
        echo "  uninstall : remove helper, lock PAM service, pinned host keys and sudo hook"
        echo "  status    : report the current state"
        exit 1
        ;;
esac
