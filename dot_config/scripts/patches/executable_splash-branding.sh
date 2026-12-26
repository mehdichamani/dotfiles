#!/usr/bin/env bash
# ==============================================================================
# Omarchy Boot Splash / Login Branding (colors + custom early-boot logo)
# ==============================================================================
# Colors: ~/.config/omarchy/branding/splash-colors.conf
# Logo:   ~/.config/omarchy/branding/splash-logo.svg (optional)
#
# Colors are applied through Omarchy's official credential path. A custom SVG
# is rasterized at apply time and embedded into the initramfs copy of Logo.qml
# by a build-only mkinitcpio hook. Upstream Omarchy files are never modified.
# ==============================================================================

set -euo pipefail

ACTION="${1:-install}"

if (( EUID == 0 )) && [[ -n ${SUDO_USER:-} && ${SUDO_USER} != root ]]; then
    REAL_USER="$SUDO_USER"
    REAL_HOME="$(getent passwd "$REAL_USER" 2>/dev/null | cut -d: -f6)"
    REAL_HOME="${REAL_HOME:-/root}"
else
    REAL_USER="${USER:-$(id -un)}"
    REAL_HOME="$HOME"
fi

# Optional test-only sysroot. When set to a non-root directory, privileged
# commands and the UKI rebuild are skipped and files are written below it.
ROOT_PREFIX="${OMARCHY_SPLASH_BRANDING_SYSROOT:-}"
ROOT_PREFIX="${ROOT_PREFIX%/}"
TEST_MODE=0
if [[ -n "$ROOT_PREFIX" ]]; then
    TEST_MODE=1
fi

BRANDING_DIR="$REAL_HOME/.config/omarchy/branding"
COLORS_FILE="$BRANDING_DIR/splash-colors.conf"
LOGO_SVG="$BRANDING_DIR/splash-logo.svg"
SCREENSAVER_FILE="$BRANDING_DIR/screensaver.txt"

STATE_DIR="${ROOT_PREFIX}/etc/omarchy-splash-branding"
LOGO_PNG="$STATE_DIR/logo.png"
LOGO_HASH="$STATE_DIR/logo.sha256"
HOOK_PATH="${ROOT_PREFIX}/etc/initcpio/install/omarchy-splash-branding"
DROPIN_PATH="${ROOT_PREFIX}/etc/mkinitcpio.conf.d/zz-omarchy-splash-branding.conf"
LIVE_COLORS_FILE="${ROOT_PREFIX}/var/lib/omarchy/login/colors"
LIMINE_CONF="${ROOT_PREFIX}/boot/limine.conf"

COLORS_CMD="/usr/bin/omarchy-theme-set-splash-colors"
if (( TEST_MODE )) && [[ -n ${OMARCHY_SPLASH_BRANDING_COLORS_CMD:-} ]]; then
    COLORS_CMD="$OMARCHY_SPLASH_BRANDING_COLORS_CMD"
fi

LOGO_MAX_WIDTH=2430
LOGO_MAX_HEIGHT=570
COLOR_KEYS=(background foreground accent error)
COLOR_DEFAULTS=(1a1b26 c0caf5 a8cd76 f7768e)

TMP_DIR=""
PRIV=()
RENDER_ERROR=""
LOGO_GEN_ERROR=""
declare -A CONFIG_COLORS=()
declare -A LIVE_COLORS=()

cleanup() {
    if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
        rm -rf -- "$TMP_DIR"
    fi
}
trap cleanup EXIT

info() { printf '%s\n' "$*"; }
warn() { printf 'Warning: %s\n' "$*" >&2; }
error() { printf 'Error: %s\n' "$*" >&2; }

usage() {
    cat <<'EOF'
Usage: splash-branding.sh [install|status|generate-svg]

  install (default)  Apply splash/login colors, render the custom logo, install
                     the initramfs build hook, and rebuild the UKI.
  status             Show color config/live state and logo/build-hook state.
  generate-svg       Convert screensaver.txt into splash-logo.svg using the
                     configured accent color (does not apply/rebuild).

Files:
  ~/.config/omarchy/branding/splash-colors.conf  four colors (background,
                                                 foreground, accent, error)
  ~/.config/omarchy/branding/splash-logo.svg     optional custom SVG logo
  ~/.config/omarchy/branding/screensaver.txt     text-art fallback: converted
                                                 to an SVG logo in the accent
                                                 color when splash-logo.svg is
                                                 not present
EOF
}

parse_colors_file() {
    local file=$1
    local -n dest=$2
    dest=()

    local -A seen=()
    local line key val lineno=0

    while IFS= read -r line || [[ -n "$line" ]]; do
        lineno=$((lineno + 1))
        line="${line%$'\r'}"

        [[ "$line" =~ ^[[:space:]]*$ ]] && continue
        [[ "$line" =~ ^[[:space:]]*# ]] && continue

        if [[ "$line" =~ ^[[:space:]]*(background|foreground|accent|error)[[:space:]]*=[[:space:]]*#?([0-9A-Fa-f]{6})[[:space:]]*$ ]]; then
            key="${BASH_REMATCH[1]}"
            val="${BASH_REMATCH[2],,}"
            if [[ -n ${seen[$key]:-} ]]; then
                error "duplicate '$key' at $file:$lineno"
                return 1
            fi
            seen[$key]=1
            dest[$key]="$val"
        else
            error "invalid line at $file:$lineno (expected key=#rrggbb for background|foreground|accent|error)"
            return 1
        fi
    done < "$file"

    local k
    for k in "${COLOR_KEYS[@]}"; do
        if [[ -z ${dest[$k]:-} ]]; then
            error "missing '$k' in $file"
            return 1
        fi
    done
    return 0
}

colors_equal() {
    local k
    for k in "${COLOR_KEYS[@]}"; do
        [[ ${CONFIG_COLORS[$k]:-} == "${LIVE_COLORS[$k]:-}" ]] || return 1
    done
    return 0
}

create_default_colors_config() {
    local -a values=("${COLOR_DEFAULTS[@]}")
    if [[ -f "$LIVE_COLORS_FILE" ]] && parse_colors_file "$LIVE_COLORS_FILE" LIVE_COLORS 2>/dev/null; then
        local i k
        for i in "${!COLOR_KEYS[@]}"; do
            k="${COLOR_KEYS[$i]}"
            values[$i]="${LIVE_COLORS[$k]}"
        done
    fi

    mkdir -p "$BRANDING_DIR"
    local tmp
    tmp="$(mktemp "$BRANDING_DIR/.splash-colors.XXXXXX")"
    cat > "$tmp" <<EOF
# Omarchy boot splash and login colors used by cm patch splash-branding.
# Format: key=#rrggbb (background, foreground, accent, error are all required)
background=#${values[0]}
foreground=#${values[1]}
accent=#${values[2]}
error=#${values[3]}
EOF
    chmod 644 "$tmp"
    if (( EUID == 0 )) && [[ -n ${SUDO_USER:-} && ${SUDO_USER} != root ]]; then
        chown "$SUDO_USER" "$tmp" 2>/dev/null || true
    fi
    mv -f -- "$tmp" "$COLORS_FILE"
}

png_is_valid() {
    local file=$1 sig
    [[ -s "$file" ]] || return 1
    sig="$(od -An -tx1 -N8 -- "$file" 2>/dev/null | tr -d ' \n')"
    [[ "$sig" == "89504e470d0a1a0a" ]]
}

render_logo_png() {
    local src=$1 out=$2 err
    RENDER_ERROR=""

    if ! command -v rsvg-convert >/dev/null 2>&1; then
        RENDER_ERROR="rsvg-convert is not installed"
        return 1
    fi

    if ! err="$(rsvg-convert -a -w "$LOGO_MAX_WIDTH" -h "$LOGO_MAX_HEIGHT" "$src" -o "$out" 2>&1)"; then
        err="${err//$'\n'/ }"
        RENDER_ERROR="${err:-rsvg-convert failed}"
        RENDER_ERROR="${RENDER_ERROR:0:300}"
        return 1
    fi

    if ! png_is_valid "$out"; then
        RENDER_ERROR="renderer did not produce a valid PNG"
        return 1
    fi
    return 0
}

file_sha256() {
    sha256sum -- "$1" | awk '{print $1}'
}

svg_escape() {
    printf '%s' "$1" | sed \
        -e 's/&/\&amp;/g' \
        -e 's/</\&lt;/g' \
        -e 's/>/\&gt;/g'
}

# Convert the old ASCII/Unicode screensaver art into a standalone SVG logo.
# Uses the configured accent color so screensaver.txt keeps working without
# ImageMagick or a pre-generated PNG.
generate_screensaver_svg() {
    local src=$1 out=$2 accent=${3:-a8cd76}
    LOGO_GEN_ERROR=""

    if [[ ! -f "$src" ]]; then
        LOGO_GEN_ERROR="screensaver file not found"
        return 1
    fi

    local -a lines=()
    local line i
    while IFS= read -r line || [[ -n "$line" ]]; do
        lines+=("${line%$'\r'}")
    done < "$src"

    local rows=${#lines[@]}
    while (( rows > 0 )); do
        line="${lines[rows - 1]}"
        [[ -n "${line//[[:space:]]/}" ]] && break
        rows=$((rows - 1))
    done
    if (( rows == 0 )); then
        LOGO_GEN_ERROR="screensaver file is empty"
        return 1
    fi

    local max_cols=0 len
    for ((i = 0; i < rows; i++)); do
        line="${lines[$i]}"
        len=${#line}
        if (( len > max_cols )); then
            max_cols=$len
        fi
    done
    if (( max_cols == 0 )); then
        LOGO_GEN_ERROR="screensaver has no visible characters"
        return 1
    fi

    # Centipixel units keep bash integer math exact: cell 12.05 x line 25.33,
    # baseline 20.0, matching the old JetBrains Mono Bold text logo proportions.
    local cell_centi=1205
    local line_centi=2533
    local baseline_centi=2000
    local width_centi=$((max_cols * cell_centi))
    local height_centi=$((rows * line_centi))

    {
        printf '<svg xmlns="http://www.w3.org/2000/svg" width="%d.%02d" height="%d.%02d" viewBox="0 0 %d.%02d %d.%02d">\n' \
            $((width_centi / 100)) $((width_centi % 100)) \
            $((height_centi / 100)) $((height_centi % 100)) \
            $((width_centi / 100)) $((width_centi % 100)) \
            $((height_centi / 100)) $((height_centi % 100))
        printf '<g fill="#%s" font-family="JetBrainsMono Nerd Font, JetBrains Mono, monospace" font-weight="bold" font-size="20" xml:space="preserve">\n' "$accent"

        local j xv yv xs y_centi
        for ((i = 0; i < rows; i++)); do
            line="${lines[$i]}"
            [[ -z "${line//[[:space:]]/}" ]] && continue

            xs=""
            len=${#line}
            for ((j = 0; j < len; j++)); do
                printf -v xv '%d.%02d' $(((j * cell_centi) / 100)) $(((j * cell_centi) % 100))
                [[ -n "$xs" ]] && xs+=" "
                xs+="$xv"
            done

            y_centi=$((baseline_centi + i * line_centi))
            printf -v yv '%d.%02d' $((y_centi / 100)) $((y_centi % 100))
            printf '<text x="%s" y="%s">%s</text>\n' "$xs" "$yv" "$(svg_escape "$line")"
        done

        printf '</g>\n</svg>\n'
    } > "$out" || {
        LOGO_GEN_ERROR="could not write generated SVG"
        return 1
    }
    return 0
}

logo_source_hash() {
    local kind=$1 path=$2 accent=${3:-}
    if [[ "$kind" == "screensaver" ]]; then
        printf '%s\n%s\n' "$(file_sha256 "$path")" "$accent" | sha256sum | awk '{print $1}'
    else
        file_sha256 "$path"
    fi
}

logo_is_managed() {
    [[ -e "$HOOK_PATH" || -e "$DROPIN_PATH" || -e "$LOGO_PNG" || -e "$LOGO_HASH" ]]
}

run_priv() {
    "${PRIV[@]}" "$@"
}

acquire_privileges() {
    PRIV=()
    (( TEST_MODE )) && return 0
    (( EUID == 0 )) && return 0

    if ! command -v sudo >/dev/null 2>&1; then
        error "sudo is required to install branding files and rebuild the boot image"
        return 1
    fi
    if ! sudo -v; then
        error "sudo authentication failed"
        return 1
    fi
    PRIV=(sudo)
    return 0
}

prepare_hook_files() {
    cat > "$TMP_DIR/hook.template" <<'HOOK_EOF'
#!/bin/bash
# Build-only mkinitcpio hook installed by cm patch splash-branding (splash-branding).
# Replaces only the initramfs copy of Omarchy's Logo.qml with an Image that
# embeds the rendered custom logo as a PNG data URL. Upstream files are never
# touched. Runs after omarchy-splash and remote-unlock.

build() {
  local logo_png='@@LOGO_PNG@@'
  local splash_dir="${BUILDROOT}/usr/lib/omarchy-splash/ui"
  local target="${splash_dir}/Logo.qml"

  # Older Omarchy/Plymouth or a non-graphical image: nothing to augment.
  if [[ ! -d "$splash_dir" || ! -f "${splash_dir}/Splash.qml" || ! -f "$target" ]]; then
    return 0
  fi

  if [[ ! -s "$logo_png" ]]; then
    warning "omarchy-splash-branding: custom logo PNG is missing; keeping the default Omarchy logo"
    return 0
  fi

  local sig
  sig=$(od -An -tx1 -N8 "$logo_png" 2>/dev/null | tr -d ' \n')
  if [[ "$sig" != "89504e470d0a1a0a" ]]; then
    warning "omarchy-splash-branding: custom logo is not a valid PNG; keeping the default Omarchy logo"
    return 0
  fi

  if ! command -v base64 >/dev/null 2>&1; then
    warning "omarchy-splash-branding: base64 is unavailable; keeping the default Omarchy logo"
    return 0
  fi

  local tmp
  tmp=$(mktemp "${target}.omarchy-splash-branding.XXXXXX") || {
    warning "omarchy-splash-branding: cannot create a temporary Logo.qml; keeping the default Omarchy logo"
    return 0
  }

  if ! {
    cat <<'QML_EOF'
import QtQuick

// Generated by the omarchy-splash-branding initramfs build hook.
// The custom SVG was rendered to PNG and embedded as a data URL at apply time.
Item {
  id: logo

  property color color

  width: 810
  height: 190

  Image {
    anchors.fill: parent
    source: "data:image/png;base64,"
QML_EOF
    base64 -w 96 "$logo_png" | awk '{ print "      + \"" $0 "\"" }'
    cat <<'QML_EOF'
    fillMode: Image.PreserveAspectFit
    smooth: true
  }
}
QML_EOF
  } > "$tmp"; then
    rm -f "$tmp"
    warning "omarchy-splash-branding: failed to generate Logo.qml; keeping the default Omarchy logo"
    return 0
  fi

  if ! chmod 644 "$tmp"; then
    rm -f "$tmp"
    warning "omarchy-splash-branding: cannot set permissions on Logo.qml; keeping the default Omarchy logo"
    return 0
  fi

  if ! mv -f -- "$tmp" "$target"; then
    rm -f "$tmp"
    warning "omarchy-splash-branding: failed to replace Logo.qml; keeping the default Omarchy logo"
    return 0
  fi
}

help() {
  echo "Embeds the custom Omarchy splash logo into the initramfs copy of Logo.qml."
}
HOOK_EOF

    sed "s|@@LOGO_PNG@@|${LOGO_PNG}|g" "$TMP_DIR/hook.template" > "$TMP_DIR/hook"

    cat > "$TMP_DIR/dropin" <<'DROPIN_EOF'
# Omarchy custom splash logo build hook (installed by cm patch splash-branding).
# Appended last so it runs after omarchy-splash and remote-unlock.
if [[ " ${HOOKS[*]:-} " != *" omarchy-splash-branding "* ]]; then
  HOOKS+=(omarchy-splash-branding)
fi
DROPIN_EOF
}

install_custom_logo() {
    local png=$1 hash=$2

    printf '%s\n' "$hash" > "$TMP_DIR/hash"

    run_priv install -d -m 755 "$STATE_DIR" || return 1
    run_priv install -m 644 "$png" "$LOGO_PNG" || return 1
    run_priv install -m 644 "$TMP_DIR/hash" "$LOGO_HASH" || return 1
    run_priv install -D -m 755 "$TMP_DIR/hook" "$HOOK_PATH" || return 1
    run_priv install -D -m 644 "$TMP_DIR/dropin" "$DROPIN_PATH" || return 1
}

remove_custom_logo() {
    run_priv rm -f -- "$LOGO_PNG" "$LOGO_HASH" "$HOOK_PATH" "$DROPIN_PATH" || return 1
    run_priv rmdir -- "$STATE_DIR" 2>/dev/null || true
}

apply_colors() {
    if (( TEST_MODE )); then
        info "[test] skipping omarchy-theme-set-splash-colors (${CONFIG_COLORS[background]} ${CONFIG_COLORS[foreground]} ${CONFIG_COLORS[accent]} ${CONFIG_COLORS[error]})"
        return 0
    fi

    if [[ ! -x "$COLORS_CMD" ]]; then
        error "$COLORS_CMD is not executable; Omarchy 4.6+ theme tools are required"
        return 1
    fi

    if ! run_priv "$COLORS_CMD" \
        "${CONFIG_COLORS[background]}" \
        "${CONFIG_COLORS[foreground]}" \
        "${CONFIG_COLORS[accent]}" \
        "${CONFIG_COLORS[error]}"; then
        error "omarchy-theme-set-splash-colors failed"
        return 1
    fi
    return 0
}

rebuild_boot_image() {
    if (( TEST_MODE )); then
        info "[test] skipping boot image rebuild"
        return 0
    fi

    local -a rebuild_cmd
    if command -v limine-mkinitcpio >/dev/null 2>&1; then
        rebuild_cmd=("$(command -v limine-mkinitcpio)")
    elif command -v mkinitcpio >/dev/null 2>&1; then
        rebuild_cmd=("$(command -v mkinitcpio)" -P)
    else
        error "neither limine-mkinitcpio nor mkinitcpio was found"
        return 1
    fi

    info "Rebuilding boot image (UKI)..."
    if ! run_priv "${rebuild_cmd[@]}"; then
        error "boot image rebuild failed"
        return 1
    fi

    # Keep Limine from showing its hash-mismatch prompt after a fresh rebuild.
    if [[ -f "$LIMINE_CONF" ]]; then
        run_priv sed -i -E 's|^( +path: +boot\(\):/[^#]+)#[a-f0-9]+|\1|g' "$LIMINE_CONF" || {
            error "failed to strip Limine verification hashes from $LIMINE_CONF"
            return 1
        }
    fi
    return 0
}

action_install() {
    if [[ ! -f "$COLORS_FILE" ]]; then
        info "No color config found; creating initial $COLORS_FILE from current colors..."
        if ! create_default_colors_config; then
            error "could not create $COLORS_FILE"
            return 1
        fi
        info "Edit $COLORS_FILE and rerun 'cm patch splash-branding' to apply your own four colors."
    fi

    if ! parse_colors_file "$COLORS_FILE" CONFIG_COLORS; then
        error "invalid color config at $COLORS_FILE; no changes were made"
        return 1
    fi

    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/omarchy-splash-branding.XXXXXX")" || {
        error "could not create a temporary directory"
        return 1
    }

    local logo_ok=0
    local logo_hash=""
    local logo_kind=""
    local logo_input=""
    local logo_render_src=""
    local logo_label=""
    local logo_accent="${CONFIG_COLORS[accent]}"

    if [[ -f "$LOGO_SVG" ]]; then
        logo_kind="svg"
        logo_input="$LOGO_SVG"
        logo_render_src="$LOGO_SVG"
        logo_label="$LOGO_SVG"
    elif [[ -f "$SCREENSAVER_FILE" ]]; then
        logo_kind="screensaver"
        logo_input="$SCREENSAVER_FILE"
        logo_render_src="$TMP_DIR/screensaver-logo.svg"
        if generate_screensaver_svg "$SCREENSAVER_FILE" "$logo_render_src" "$logo_accent"; then
            logo_label="$SCREENSAVER_FILE (auto SVG, accent #${logo_accent})"
        else
            warn "could not convert $SCREENSAVER_FILE to SVG ($LOGO_GEN_ERROR); using the default Omarchy logo"
            logo_kind=""
            logo_input=""
            logo_render_src=""
        fi
    else
        warn "custom logo not found at $LOGO_SVG and no $SCREENSAVER_FILE; using the default Omarchy logo"
    fi

    if [[ -n "$logo_render_src" ]]; then
        if ! command -v rsvg-convert >/dev/null 2>&1; then
            warn "rsvg-convert is not installed; cannot render logo from $logo_label; using the default Omarchy logo"
        elif ! render_logo_png "$logo_render_src" "$TMP_DIR/logo.png"; then
            warn "invalid logo SVG from $logo_label ($RENDER_ERROR); using the default Omarchy logo"
        else
            logo_ok=1
            logo_hash="$(logo_source_hash "$logo_kind" "$logo_input" "$logo_accent")"
            if ! prepare_hook_files; then
                error "could not prepare the splash branding build hook"
                return 1
            fi
        fi
    fi

    local had_logo=0
    if logo_is_managed; then
        had_logo=1
    fi

    if ! acquire_privileges; then
        return 1
    fi

    info "Applying splash/login colors (background #${CONFIG_COLORS[background]}, foreground #${CONFIG_COLORS[foreground]}, accent #${CONFIG_COLORS[accent]}, error #${CONFIG_COLORS[error]})..."
    if ! apply_colors; then
        error "colors were not applied; custom logo state was left unchanged"
        return 1
    fi

    if (( logo_ok )); then
        if ! install_custom_logo "$TMP_DIR/logo.png" "$logo_hash"; then
            error "failed to install the custom splash logo files"
            return 1
        fi
        info "Custom splash logo installed from $logo_label (hash ${logo_hash:0:12}...; initramfs copy only)."
    else
        if (( had_logo )); then
            if ! remove_custom_logo; then
                error "failed to remove the previous custom splash logo state"
                return 1
            fi
            info "Custom splash logo disabled; the default Omarchy logo will be used."
        else
            info "No custom splash logo enabled; keeping the default Omarchy logo."
        fi
    fi

    if (( logo_ok || had_logo )); then
        if ! rebuild_boot_image; then
            error "branding files were updated but the boot image rebuild failed"
            return 1
        fi
    fi

    info "Done. Colors apply to both the boot splash and login screen; the custom logo applies to early-boot only."
    return 0
}

action_status() {
    info "Colors:"
    if [[ ! -f "$COLORS_FILE" ]]; then
        info "  Config: MISSING ($COLORS_FILE; install creates it from current colors)"
    elif parse_colors_file "$COLORS_FILE" CONFIG_COLORS 2>/dev/null; then
        info "  Config: OK (background=#${CONFIG_COLORS[background]}, foreground=#${CONFIG_COLORS[foreground]}, accent=#${CONFIG_COLORS[accent]}, error=#${CONFIG_COLORS[error]})"
        if [[ -f "$LIVE_COLORS_FILE" ]] && parse_colors_file "$LIVE_COLORS_FILE" LIVE_COLORS 2>/dev/null; then
            if colors_equal; then
                info "  Live: IN SYNC"
            else
                info "  Live: DIFFERS (run: cm patch splash-branding)"
            fi
        else
            info "  Live: UNKNOWN ($LIVE_COLORS_FILE missing or invalid)"
        fi
    else
        info "  Config: INVALID ($COLORS_FILE)"
    fi

    info "Logo:"
    local logo_kind="" logo_input="" logo_render_src="" logo_label=""
    local logo_accent="${CONFIG_COLORS[accent]:-a8cd76}"

    if [[ ! -f "$LOGO_SVG" && ! -f "$SCREENSAVER_FILE" ]]; then
        info "  SVG: NOT SET (no splash-logo.svg or screensaver.txt; default Omarchy logo)"
        if logo_is_managed; then
            info "  Build: CUSTOM STATE INSTALLED (run: cm patch splash-branding to fall back to default)"
        else
            info "  Build: DEFAULT"
        fi
        return 0
    fi

    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/omarchy-splash-status.XXXXXX")" || {
        info "  SVG: CANNOT VALIDATE (temporary directory unavailable)"
        return 0
    }

    if [[ -f "$LOGO_SVG" ]]; then
        logo_kind="svg"
        logo_input="$LOGO_SVG"
        logo_render_src="$LOGO_SVG"
        logo_label="$LOGO_SVG"
    else
        logo_kind="screensaver"
        logo_input="$SCREENSAVER_FILE"
        logo_render_src="$TMP_DIR/screensaver-logo.svg"
        if ! generate_screensaver_svg "$SCREENSAVER_FILE" "$logo_render_src" "$logo_accent"; then
            info "  SVG: INVALID ($LOGO_GEN_ERROR; apply falls back to the default logo)"
            if logo_is_managed; then
                info "  Build: CUSTOM STATE INSTALLED (run: cm patch splash-branding to disable)"
            else
                info "  Build: DEFAULT"
            fi
            return 0
        fi
        logo_label="auto-generated from $SCREENSAVER_FILE (accent #${logo_accent})"
    fi

    if ! render_logo_png "$logo_render_src" "$TMP_DIR/logo.png"; then
        info "  SVG: INVALID ($RENDER_ERROR; apply falls back to the default logo)"
        if logo_is_managed; then
            info "  Build: CUSTOM STATE INSTALLED (run: cm patch splash-branding to disable)"
        else
            info "  Build: DEFAULT"
        fi
        return 0
    fi

    info "  SVG: OK ($logo_label)"
    local hash
    hash="$(logo_source_hash "$logo_kind" "$logo_input" "$logo_accent")"
    if [[ -f "$HOOK_PATH" && -f "$DROPIN_PATH" && -f "$LOGO_PNG" && -f "$LOGO_HASH" ]] &&
        png_is_valid "$LOGO_PNG" &&
        [[ "$(cat "$LOGO_HASH" 2>/dev/null)" == "$hash" ]]; then
        info "  Build: READY (custom logo embedded on the next build; hook installed)"
    else
        info "  Build: NEEDS APPLY (build hook, rendered PNG, or SHA is missing/stale; run: cm patch splash-branding)"
    fi
    return 0
}

action_generate_svg() {
    if [[ ! -f "$SCREENSAVER_FILE" ]]; then
        error "screensaver file not found: $SCREENSAVER_FILE"
        return 1
    fi
    if [[ -e "$LOGO_SVG" ]]; then
        error "$LOGO_SVG already exists; remove/rename it first (it takes precedence over screensaver.txt)"
        return 1
    fi

    if [[ ! -f "$COLORS_FILE" ]]; then
        info "No color config found; creating initial $COLORS_FILE from current colors..."
        if ! create_default_colors_config; then
            error "could not create $COLORS_FILE"
            return 1
        fi
    fi
    if ! parse_colors_file "$COLORS_FILE" CONFIG_COLORS; then
        error "invalid color config at $COLORS_FILE"
        return 1
    fi

    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/omarchy-splash-svg.XXXXXX")" || {
        error "could not create a temporary directory"
        return 1
    }

    local out="$TMP_DIR/splash-logo.svg"
    if ! generate_screensaver_svg "$SCREENSAVER_FILE" "$out" "${CONFIG_COLORS[accent]}"; then
        error "could not convert $SCREENSAVER_FILE to SVG: $LOGO_GEN_ERROR"
        return 1
    fi

    mkdir -p "$BRANDING_DIR"
    install -m 644 "$out" "$LOGO_SVG"
    info "Wrote $LOGO_SVG from $SCREENSAVER_FILE using accent #${CONFIG_COLORS[accent]}."
    info "Run 'cm patch splash-branding' to apply it. This SVG bakes the current accent color; remove it to let screensaver.txt regenerate automatically when accent changes."
    return 0
}

case "$ACTION" in
    install|apply)
        action_install
        ;;
    status)
        action_status
        ;;
    generate-svg|export-svg)
        action_generate_svg
        ;;
    -h|--help|help)
        usage
        ;;
    *)
        error "unknown action '$ACTION'"
        usage >&2
        exit 2
        ;;
esac
