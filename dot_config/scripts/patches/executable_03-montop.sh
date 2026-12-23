#!/usr/bin/env bash
# ==============================================================================
# 04-montop.sh
# Installs Montop (a system monitor for Omarchy) from source, because it is not
# in Omarchy's package repository yet:
#   - clones/updates carroarmato0/montop in ~/projects/montop
#   - builds and installs the pacman package with the project's bin/install
#   - links Montop's agent skill with `montop skill install`
#
# Usage: 04-montop.sh [install|uninstall|status]
# ==============================================================================
set -uo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

ACTION="${1:-install}"

REPO_URL="https://github.com/carroarmato0/montop.git"
SRC_DIR="${MONTOP_SRC:-$HOME/projects/montop}"
SKILL_LINK="$HOME/.agents/skills/montop"

pkg_version() {
    pacman -Q montop 2>/dev/null | awk '{print $2}'
}

src_version() {
    local f="$SRC_DIR/pkgbuild/PKGBUILD"
    [[ -f "$f" ]] || return 0
    sed -n 's/^pkgver=//p' "$f" | head -n 1
}

have() { command -v "$1" >/dev/null 2>&1; }

sync_source() {
    if [[ -d "$SRC_DIR/.git" ]]; then
        echo -e "${BLUE}→ Updating Montop source in $SRC_DIR...${NC}"
        if ! git -C "$SRC_DIR" fetch --tags --prune; then
            echo -e "${RED}✗ Could not fetch $REPO_URL${NC}"
            return 1
        fi
        git -C "$SRC_DIR" reset --hard '@{upstream}' || return 1
    else
        echo -e "${BLUE}→ Cloning Montop into $SRC_DIR...${NC}"
        mkdir -p "$(dirname "$SRC_DIR")"
        if ! git clone "$REPO_URL" "$SRC_DIR"; then
            echo -e "${RED}✗ Could not clone $REPO_URL${NC}"
            return 1
        fi
    fi
}

install_patch() {
    sync_source || return 1

    local want have_ver
    want="$(src_version)"
    have_ver="$(pkg_version)"

    if [[ -n "$have_ver" && -n "$want" && "${have_ver%-*}" == "$want" && -L "$SKILL_LINK" ]]; then
        echo -e "${GREEN}✓ montop $have_ver is already installed.${NC}"
        echo "  Force a rebuild with: sudo pacman -R montop && $0 install"
        return 0
    fi

    echo -e "${BLUE}→ Building and installing montop ${want:-from source}...${NC}"
    echo "  This runs 'bin/install' (makepkg -fsi) and will ask for sudo."
    if ! ( cd "$SRC_DIR" && ./bin/install ); then
        echo -e "${RED}✗ Build/install failed.${NC}"
        return 1
    fi

    if have montop; then
        if montop skill install >/dev/null 2>&1; then
            echo -e "${GREEN}✓${NC} agent skill linked at $SKILL_LINK"
        else
            echo -e "${YELLOW}!${NC} could not link the montop agent skill (run: montop skill install)"
        fi
    fi

    echo -e "${GREEN}✓ montop $(pkg_version) installed.${NC}"
    echo "  Open it with: montop open   (or Super + Space → Montop)"
}

uninstall_patch() {
    local rc=0
    echo -e "${BLUE}→ Removing montop...${NC}"

    if have montop; then
        montop skill remove >/dev/null 2>&1 || true
    fi

    if [[ -n "$(pkg_version)" ]]; then
        sudo pacman -R montop || rc=1
    else
        echo "  package already absent"
    fi

    echo -e "${BLUE}i${NC} source checkout kept in $SRC_DIR"
    return "$rc"
}

status() {
    local rc=0 have_ver want
    have_ver="$(pkg_version)"
    want="$(src_version)"

    echo -e "${BLUE}Montop${NC}"

    if [[ -n "$have_ver" ]]; then
        if [[ -n "$want" && "${have_ver%-*}" != "$want" ]]; then
            echo -e "  ${YELLOW}!${NC} package $have_ver installed (source has $want)"
            rc=1
        else
            echo -e "  ${GREEN}✓${NC} package montop $have_ver"
        fi
    else
        echo -e "  ${RED}✗${NC} package montop is not installed"
        rc=1
    fi

    if have montop; then
        echo -e "  ${GREEN}✓${NC} $(command -v montop)"
    else
        echo -e "  ${RED}✗${NC} montop binary not found in PATH"
        rc=1
    fi

    if [[ -L "$SKILL_LINK" ]]; then
        echo -e "  ${GREEN}✓${NC} agent skill → $(readlink "$SKILL_LINK")"
    else
        echo -e "  ${YELLOW}!${NC} agent skill not linked (run: montop skill install)"
    fi

    if [[ -z "$have_ver" ]]; then
        echo -e "${YELLOW}Status: NOT INSTALLED${NC} (run: cm patch 4)"
    else
        echo -e "${GREEN}Status: INSTALLED${NC}"
    fi
    return "$rc"
}

case "$ACTION" in
    install|apply)           install_patch ;;
    uninstall|revert|remove) uninstall_patch ;;
    status|check)            status ;;
    *)
        echo "Usage: $0 [install|uninstall|status]"
        echo "  install   : clone/update the source, build and install montop (default)"
        echo "  uninstall : remove the montop package and its agent skill"
        echo "  status    : report the installed version and skill link"
        exit 1
        ;;
esac
