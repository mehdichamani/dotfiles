#!/usr/bin/env bash
# ==============================================================================
# 03-playwright-browser.sh
# Wires the Playwright CLI browser stack into OpenCode:
#   - installs/refreshes the playwright-cli agent skill (~/.agents/skills)
#   - points Playwright's cached ffmpeg revisions at the system ffmpeg
#
# Uses the browser and ffmpeg already present on Omarchy (/usr/bin/chromium,
# /usr/bin/ffmpeg). No Playwright browser download is needed.
# ==============================================================================
set -uo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

ACTION="${1:-install}"

PLAYWRIGHT_BIN="${PLAYWRIGHT_BIN:-playwright}"
SKILL_DIR="$HOME/.agents/skills/playwright-cli"
CHROMIUM="/usr/bin/chromium"
FFMPEG="/usr/bin/ffmpeg"

have() { command -v "$1" >/dev/null 2>&1; }

pw_version() {
    "$PLAYWRIGHT_BIN" --version 2>/dev/null | sed 's/^Version //'
}

display_path() {
    local p="$1"
    if [[ "$p" == "$HOME"* ]]; then
        printf '~%s' "${p#"$HOME"}"
    else
        printf '%s' "$p"
    fi
}

ffmpeg_links() {
    local f
    for f in "$HOME"/.cache/ms-playwright/ffmpeg-*/ffmpeg-linux; do
        [[ -e "$f" ]] || continue
        printf '%s\n' "$f"
    done
}

status() {
    local rc=0 found=0 f rel
    echo -e "${BLUE}Playwright browser stack${NC}"

    if have "$PLAYWRIGHT_BIN"; then
        echo -e "  ${GREEN}✓${NC} playwright $(pw_version)"
    else
        echo -e "  ${RED}✗${NC} playwright missing (run: mise install)"
        rc=1
    fi

    for b in "$CHROMIUM" "$FFMPEG"; do
        if [[ -x "$b" ]]; then
            echo -e "  ${GREEN}✓${NC} $b"
        else
            echo -e "  ${RED}✗${NC} $b missing"
            rc=1
        fi
    done

    if [[ -f "$SKILL_DIR/SKILL.md" ]]; then
        echo -e "  ${GREEN}✓${NC} skill $(display_path "$SKILL_DIR")"
    else
        echo -e "  ${YELLOW}!${NC} skill $(display_path "$SKILL_DIR") not installed"
        rc=1
    fi

    while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        found=1
        rel=$(display_path "$f")
        if [[ -L "$f" && "$(readlink "$f")" == "$FFMPEG" ]]; then
            echo -e "  ${GREEN}✓${NC} $rel -> $FFMPEG"
        else
            echo -e "  ${YELLOW}!${NC} $rel not linked to $FFMPEG"
            rc=1
        fi
    done < <(ffmpeg_links)

    if [[ "$found" -eq 0 ]]; then
        echo -e "  ${BLUE}i${NC} no cached Playwright ffmpeg revision to link yet"
    fi

    return "$rc"
}

install_patch() {
    local rc=0 f rel
    echo -e "${BLUE}→ Installing Playwright browser stack...${NC}"

    if ! have "$PLAYWRIGHT_BIN"; then
        echo -e "${RED}✗ playwright is not installed.${NC}"
        echo "  Run 'mise install' (playwright is declared in the mise config), then retry."
        return 1
    fi
    echo -e "${GREEN}✓${NC} playwright $(pw_version)"

    for b in "$CHROMIUM" "$FFMPEG"; do
        if [[ ! -x "$b" ]]; then
            echo -e "${RED}✗ missing $b${NC}"
            rc=1
        fi
    done
    [[ "$rc" -eq 0 ]] || return 1

    echo -e "${BLUE}→ installing agent skill...${NC}"
    if "$PLAYWRIGHT_BIN" cli install --skills=agents --global >/dev/null 2>&1; then
        echo -e "${GREEN}✓${NC} skill $(display_path "$SKILL_DIR")"
    else
        echo -e "${RED}✗ could not install the playwright-cli skill${NC}"
        rc=1
    fi

    while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        rel=$(display_path "$f")
        if [[ -L "$f" && "$(readlink "$f")" == "$FFMPEG" ]]; then
            echo -e "${GREEN}✓${NC} $rel already linked"
            continue
        fi
        [[ -L "$f" ]] || rm -f "$f"
        if ln -sf "$FFMPEG" "$f"; then
            echo -e "${GREEN}✓${NC} linked $rel -> $FFMPEG"
        else
            echo -e "${RED}✗ could not link $rel${NC}"
            rc=1
        fi
    done < <(ffmpeg_links)

    if [[ "$rc" -eq 0 ]]; then
        echo -e "${GREEN}✓ Playwright browser stack is ready.${NC}"
        echo "  Try: playwright-cli open https://example.com"
    fi

    return "$rc"
}

uninstall_patch() {
    local rc=0
    echo -e "${BLUE}→ Removing the playwright-cli agent skill...${NC}"
    if [[ -d "$SKILL_DIR" ]]; then
        if rm -rf "$SKILL_DIR"; then
            echo -e "${GREEN}✓${NC} removed $(display_path "$SKILL_DIR")"
        else
            rc=1
        fi
    else
        echo "  skill already absent"
    fi
    echo -e "${BLUE}i${NC} ffmpeg symlinks left in place: video recording needs them"
    return "$rc"
}

case "$ACTION" in
    install|apply)           install_patch ;;
    uninstall|revert|remove) uninstall_patch ;;
    status|check)            status ;;
    *)
        echo "Usage: $0 [install|uninstall|status]"
        echo "  install   : install the agent skill and link the system ffmpeg (default)"
        echo "  uninstall : remove the agent skill"
        echo "  status    : report the current state"
        exit 1
        ;;
esac
