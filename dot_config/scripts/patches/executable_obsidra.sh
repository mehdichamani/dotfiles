#!/usr/bin/env bash
# ==============================================================================
# obsidra.sh
# Installs/updates Obsidra (file manager) from GitHub releases and makes it the
# default handler for folders (xdg-mime inode/directory).
#
# Usage: obsidra.sh [install|uninstall|status]
# Removable with: cm patch obsidra uninstall
# ==============================================================================
set -uo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

ACTION="${1:-install}"

REPO="maremon7415/obsidra"
PKG="obsidra"
DESKTOP_ID="io.github.maremon7415.Obsidra.desktop"
LATEST_URL="https://github.com/$REPO/releases/latest"

have() { command -v "$1" >/dev/null 2>&1; }

TMP_DIR=""
cleanup() {
    [[ -n "$TMP_DIR" ]] && rm -rf "$TMP_DIR"
}
trap cleanup EXIT

pkg_version() {
    pacman -Q "$PKG" 2>/dev/null | awk '{print $2}'
}

latest_tag() {
    local url
    url=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "$LATEST_URL") || return 1
    printf '%s\n' "${url##*/}"
}

current_mime() {
    xdg-mime query default inode/directory 2>/dev/null
}

set_default_mime() {
    if xdg-mime default "$DESKTOP_ID" inode/directory; then
        echo -e "${GREEN}✓${NC} default folder handler: $(current_mime)"
    else
        echo -e "${RED}✗${NC} could not set $DESKTOP_ID for inode/directory"
        return 1
    fi
}

restart_portal() {
    if ! have systemctl || ! systemctl --user cat xdg-desktop-portal.service >/dev/null 2>&1; then
        echo -e "${YELLOW}!${NC} xdg-desktop-portal service not available; log out and in to apply file window changes"
        return 0
    fi

    echo -e "${BLUE}→ Restarting xdg-desktop-portal...${NC}"
    if systemctl --user restart xdg-desktop-portal.service; then
        echo -e "${GREEN}✓${NC} xdg-desktop-portal restarted"
    else
        echo -e "${YELLOW}!${NC} could not restart xdg-desktop-portal; log out and in to apply"
    fi
}

status() {
    local rc=0 have_ver mime
    have_ver="$(pkg_version)"
    mime="$(current_mime)"

    echo -e "${BLUE}Obsidra${NC}"

    if [[ -n "$have_ver" ]]; then
        echo -e "  ${GREEN}✓${NC} package obsidra $have_ver"
    else
        echo -e "  ${RED}✗${NC} package obsidra is not installed"
        rc=1
    fi

    if [[ -f "/usr/share/applications/$DESKTOP_ID" ]]; then
        echo -e "  ${GREEN}✓${NC} $DESKTOP_ID"
    else
        echo -e "  ${RED}✗${NC} $DESKTOP_ID missing"
        rc=1
    fi

    if [[ "$mime" == "$DESKTOP_ID" ]]; then
        echo -e "  ${GREEN}✓${NC} xdg-mime inode/directory -> $mime"
    else
        echo -e "  ${YELLOW}!${NC} xdg-mime inode/directory -> ${mime:-<none>}"
        rc=1
    fi

    return "$rc"
}

install_patch() {
    local tag ver have_ver tmp pkgfile

    if ! have pacman || ! have curl || ! have sha256sum || ! have xdg-mime; then
        echo -e "${RED}✗${NC} This patch needs pacman, curl, sha256sum and xdg-mime."
        return 1
    fi

    echo -e "${BLUE}→ Checking the latest Obsidra release...${NC}"
    tag="$(latest_tag)" || {
        echo -e "${RED}✗ Could not reach GitHub for the latest release.${NC}"
        return 1
    }
    ver="${tag#v}"
    have_ver="$(pkg_version)"

    if [[ -n "$have_ver" && "${have_ver%-*}" == "$ver" ]]; then
        echo -e "${GREEN}✓${NC} obsidra $have_ver is already installed."
        set_default_mime || return 1
        restart_portal
        return 0
    fi

    tmp="$(mktemp -d)" || return 1
    TMP_DIR="$tmp"

    pkgfile="${PKG}-${ver}-1-x86_64.pkg.tar.zst"
    echo -e "${BLUE}→ Downloading obsidra ${ver} from GitHub...${NC}"
    if ! curl -fL --progress-bar -o "$tmp/$pkgfile" \
        "https://github.com/$REPO/releases/download/$tag/$pkgfile"; then
        echo -e "${RED}✗ Could not download $pkgfile${NC}"
        return 1
    fi
    if ! curl -fsSL -o "$tmp/SHA256SUMS" \
        "https://github.com/$REPO/releases/download/$tag/SHA256SUMS"; then
        echo -e "${RED}✗ Could not download SHA256SUMS${NC}"
        return 1
    fi

    grep -q " $pkgfile\$" "$tmp/SHA256SUMS" || {
        echo -e "${RED}✗ $pkgfile is missing from SHA256SUMS${NC}"
        return 1
    }
    if ! ( cd "$tmp" && sha256sum -c --ignore-missing SHA256SUMS ); then
        echo -e "${RED}✗ Checksum verification failed${NC}"
        return 1
    fi
    echo -e "${GREEN}✓${NC} checksum verified"

    echo -e "${BLUE}→ Installing obsidra with pacman (sudo may ask for your password)...${NC}"
    if ! sudo pacman -U --noconfirm "$tmp/$pkgfile"; then
        echo -e "${RED}✗ Package installation failed${NC}"
        return 1
    fi
    echo -e "${GREEN}✓${NC} obsidra $(pkg_version) installed"

    set_default_mime || return 1
    restart_portal
}

uninstall_patch() {
    local rc=0 mime
    echo -e "${BLUE}→ Removing obsidra...${NC}"

    if [[ -n "$(pkg_version)" ]]; then
        sudo pacman -R --noconfirm "$PKG" || rc=1
    else
        echo "  package already absent"
    fi

    mime="$(current_mime)"
    if [[ "$mime" == "$DESKTOP_ID" ]]; then
        xdg-mime default folio.desktop inode/directory || rc=1
    fi

    restart_portal
    echo -e "${BLUE}i${NC} Obsidra settings in ~/.config/obsidra were left alone"
    return "$rc"
}

case "$ACTION" in
    install|apply)            install_patch ;;
    uninstall|revert|remove)  uninstall_patch ;;
    status|check)             status ;;
    *)
        echo "Usage: $0 [install|uninstall|status]"
        echo "  install   : download latest Obsidra from GitHub, install it, set xdg-mime default"
        echo "  uninstall : remove the package and restore folio as folder handler"
        echo "  status    : report the current state"
        exit 1
        ;;
esac
