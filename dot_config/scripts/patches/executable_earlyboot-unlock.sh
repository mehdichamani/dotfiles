#!/usr/bin/env bash
# ==============================================================================
# earlyboot-unlock.sh
# Omarchy Early-Boot Remote Unlock & Plymouth Setup & Manager
# ==============================================================================
# Pure Drop-in Architecture (Never modifies upstream Omarchy system files)
# Visual Debugging & Overlay Message on Plymouth Screen
#
# Installs early-boot LUKS remote unlock (TinySSH LAN, Tailscale, or hybrid)
# with a verified boot-stage checklist, resilient cryptsetup_shell, and a
# one-boot autologin guard after secure remote unlocks.
#
# Usage: earlyboot-unlock.sh [--yes] [--port N] [install [lan|tailscale|hybrid]|uninstall|status]
# Removable with: cm patch earlyboot-unlock uninstall --yes
# Port rules, design decisions and NAT topology (repo-only doc, not applied):
#   docs/earlyboot-unlock.md
# ==============================================================================

set -euo pipefail

# ANSI Colors (disabled when not interactive or NO_COLOR is set)
IS_TTY=false
[[ -t 0 && -t 1 ]] && IS_TTY=true
if [[ "$IS_TTY" == true && -z "${NO_COLOR:-}" ]]; then
    RED='\033[1;31m'
    GREEN='\033[1;32m'
    YELLOW='\033[1;33m'
    BLUE='\033[1;34m'
    CYAN='\033[1;36m'
    WHITE='\033[1;37m'
    MAGENTA='\033[1;35m'
    NC='\033[0m'
else
    RED='' GREEN='' YELLOW='' BLUE='' CYAN='' WHITE='' MAGENTA='' NC=''
fi

# Drop-in Paths (Must sort AFTER omarchy_hooks.conf in sort -V order)
HOOKS_CONF="/etc/mkinitcpio.conf.d/remote-unlock.conf"
MODULES_CONF="/etc/mkinitcpio.conf.d/remote-unlock-driver.conf"
LIMINE_CONF="/etc/limine-entry-tool.d/remote-unlock.conf"
CMDLINE_CONF="/etc/cmdline.d/remote-unlock.conf"
AUTOLOGIN_SERVICE="/etc/systemd/system/remote-unlock-no-autologin.service"
NO_AUTOLOGIN_HELPER="/usr/lib/omarchy-earlyboot/no-autologin"
HOOK_REMOTE_UNLOCK_INSTALL="/etc/initcpio/install/remote-unlock"
HOOK_REMOTE_UNLOCK_RUN="/etc/initcpio/hooks/remote-unlock"
HOOK_NETCONF_RUN="/etc/initcpio/hooks/netconf"
TINYSSH_DIR="/etc/tinyssh"
PACMAN_HOOK="/etc/pacman.d/hooks/mkinitcpio-tailscale.hook"

SSH_PORT="${EARLYBOOT_SSH_PORT:-22457}"
ASSUME_YES=false

get_user_home() {
    local user_name="${SUDO_USER:-$USER}"
    getent passwd "${user_name}" 2>/dev/null | cut -d: -f6
}

validate_port() {
    if [[ ! "$SSH_PORT" =~ ^[0-9]+$ ]] || (( 10#$SSH_PORT < 1 || 10#$SSH_PORT > 65535 )); then
        printf "${RED}[✗] Invalid port: %s (expected 1-65535)${NC}\n" "$SSH_PORT" >&2
        exit 1
    fi
    SSH_PORT=$((10#$SSH_PORT))
}

# Elevate to root for install/uninstall, preserving flags and mode.
require_root() {
    if [[ "$EUID" -eq 0 ]]; then
        return 0
    fi
    printf "${BLUE}→ This action needs root; re-running with sudo...${NC}\n"
    exec sudo --preserve-env=EARLYBOOT_MODE,EARLYBOOT_SSH_PORT -- "$0" "$@"
}

# Pick one option with an interactive menu (gum/whiptail/dialog), falling back
# to a numbered prompt. Options are passed as "tag Label" strings; prints tag.
choose_tag() {
    local prompt="$1"
    shift
    local -a options=("$@")
    local selection=""
    [[ "$IS_TTY" == true ]] || return 1
    (( ${#options[@]} > 0 )) || return 1

    if command -v gum >/dev/null 2>&1; then
        # Pass options as arguments and keep stderr attached to the terminal:
        # gum renders its interactive UI on stderr while printing the selected
        # line on stdout (captured here).
        selection="$(gum choose --header "$prompt" --height $(( ${#options[@]} + 3 )) -- "${options[@]}" || true)"
        [[ -n "$selection" ]] || return 1
        printf '%s' "${selection%% *}"
        return 0
    fi

    if command -v whiptail >/dev/null 2>&1 || command -v dialog >/dev/null 2>&1; then
        local -a menu_args=()
        local opt tag label
        for opt in "${options[@]}"; do
            tag="${opt%% *}"
            label="${opt#* }"
            menu_args+=("$tag" "$label")
        done
        if command -v whiptail >/dev/null 2>&1; then
            selection="$(whiptail --title "Early-Boot Remote Unlock" --menu "$prompt" 20 78 10 "${menu_args[@]}" 3>&1 1>&2 2>&3 || true)"
        else
            selection="$(dialog --title "Early-Boot Remote Unlock" --menu "$prompt" 20 78 10 "${menu_args[@]}" 3>&1 1>&2 2>&3 || true)"
        fi
        [[ -n "$selection" ]] || return 1
        printf '%s' "$selection"
        return 0
    fi

    local idx=1 choice=""
    {
        printf '%s\n' "$prompt"
        for opt in "${options[@]}"; do
            printf '  %d) %s\n' "$idx" "${opt#* }"
            idx=$((idx + 1))
        done
    } >&2
    read -r -p "Choice [1-${#options[@]}]: " choice || return 1
    if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#options[@]} )); then
        selection="${options[$((choice - 1))]}"
        printf '%s' "${selection%% *}"
        return 0
    fi
    for opt in "${options[@]}"; do
        if [[ "${opt%% *}" == "$choice" ]]; then
            printf '%s' "$choice"
            return 0
        fi
    done
    return 1
}

# Yes/no confirmation. --yes skips prompts; non-interactive runs without
# --yes are refused so destructive actions are never implicit.
confirm_action() {
    local prompt="$1"
    [[ "$ASSUME_YES" == true ]] && return 0
    if [[ "$IS_TTY" != true ]]; then
        printf "${RED}Confirmation required; re-run with --yes for non-interactive use.${NC}\n" >&2
        return 1
    fi

    if command -v gum >/dev/null 2>&1; then
        gum confirm --affirmative "Yes" --negative "No" "$prompt"
        return $?
    fi
    if command -v whiptail >/dev/null 2>&1; then
        whiptail --title "Confirm" --yesno "$prompt" 14 78
        return $?
    fi
    local answer=""
    read -r -p "$prompt [y/N]: " answer || return 1
    [[ "$answer" =~ ^[Yy]$ ]]
}

current_installed_mode() {
    [[ -f "$HOOKS_CONF" ]] || return 0
    local has_tinyssh=0 has_tailscale=0
    grep -q 'tinyssh' "$HOOKS_CONF" && has_tinyssh=1
    grep -q 'tailscale' "$HOOKS_CONF" && has_tailscale=1
    if [[ "$has_tinyssh" -eq 1 && "$has_tailscale" -eq 1 ]]; then
        echo "hybrid"
    elif [[ "$has_tinyssh" -eq 1 ]]; then
        echo "lan"
    elif [[ "$has_tailscale" -eq 1 ]]; then
        echo "tailscale"
    fi
}

# Auto-detect physical ethernet interface & kernel driver module
detect_network_hardware() {
    DETECTED_INTERFACE=""
    DETECTED_DRIVER=""

    # 1. Search /sys/class/net for active physical ethernet interfaces
    for iface in /sys/class/net/*; do
        local name="${iface##*/}"
        # Skip loopback, wireless, virtual interfaces
        [ "$name" = "lo" ] && continue
        [ -e "$iface/wireless" ] && continue
        [[ "$name" =~ ^(wl|ww|docker|br-|veth|wg|tailscale) ]] && continue

        local driver_link="$iface/device/driver"
        if [ -d "$driver_link" ]; then
            local drv
            drv="$(basename "$(readlink -f "$driver_link")")"
            local carrier="0"
            [ -f "$iface/carrier" ] && carrier="$(cat "$iface/carrier" 2>/dev/null || echo 0)"

            # Prioritize cable-connected interface (carrier=1)
            if [ "$carrier" = "1" ]; then
                DETECTED_INTERFACE="$name"
                DETECTED_DRIVER="$drv"
                break
            elif [ -z "$DETECTED_INTERFACE" ]; then
                DETECTED_INTERFACE="$name"
                DETECTED_DRIVER="$drv"
            fi
        fi
    done

    # 2. Fallback to lspci if driver not found
    if [ -z "$DETECTED_DRIVER" ] && command -v lspci >/dev/null 2>&1; then
        local pci_driver
        pci_driver="$(lspci -nnk 2>/dev/null | grep -iA3 -E "Ethernet controller" | grep "Kernel driver in use:" | head -n1 | awk '{print $5}')"
        [ -n "$pci_driver" ] && DETECTED_DRIVER="$pci_driver"
    fi

    # 3. Fallback defaults
    DETECTED_INTERFACE="${DETECTED_INTERFACE:-eno1}"
    DETECTED_DRIVER="${DETECTED_DRIVER:-e1000e}"
}

# Detect Host Profile
detect_profile() {
    detect_network_hardware

    local host_name=""
    local user_name="${SUDO_USER:-$USER}"
    local user_home
    user_home=$(getent passwd "${user_name}" 2>/dev/null | cut -d: -f6)
    user_home="${user_home:-$HOME}"

    if [ -f "${user_home}/.config/name" ]; then
        host_name="$(tr -d '[:space:]' < "${user_home}/.config/name")"
    fi

    if [ -z "$host_name" ]; then
        host_name="$(hostname 2>/dev/null || uname -n)"
    fi

    case "$host_name" in
        home|Home*|homeomarchy)
            PROFILE="home"
            INTERFACE="${DETECTED_INTERFACE}"
            DRIVER_MODULE="${DETECTED_DRIVER}"
            HOSTNAME="HomeOmarchy"
            STATIC_IP="192.168.0.100"
            GATEWAY="192.168.0.1"
            NETMASK="255.255.255.0"
            KERNEL_NET_CMD="ip=${STATIC_IP}::${GATEWAY}:${NETMASK}:${HOSTNAME}:${INTERFACE}:none netconf_timeout=30"
            ;;
        work|Work*|workomarchy|WorkOmarchy)
            PROFILE="work"
            INTERFACE="${DETECTED_INTERFACE}"
            DRIVER_MODULE="${DETECTED_DRIVER}"
            STATIC_IP="192.168.1.100"
            GATEWAY="192.168.1.1"
            NETMASK="255.255.255.0"
            HOSTNAME="WorkOmarchy"
            KERNEL_NET_CMD="ip=${STATIC_IP}::${GATEWAY}:${NETMASK}:${HOSTNAME}:${INTERFACE}:none netconf_timeout=30"
            ;;
        *)
            PROFILE="custom"
            HOSTNAME="omarchy"
            INTERFACE="${DETECTED_INTERFACE}"
            DRIVER_MODULE="${DETECTED_DRIVER}"
            STATIC_IP=""
            GATEWAY=""
            NETMASK=""
            KERNEL_NET_CMD="ip=::::${HOSTNAME}:${INTERFACE}:dhcp netconf_timeout=45"
            ;;
    esac
}

# Resolve the Tailscale IPv4 of the *-initrd node for status/hints.
detect_tailscale_initrd_ip() {
    local detected=""
    if command -v tailscale >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
        detected="$(tailscale status --json 2>/dev/null | python3 -c '
import json, sys
want = sys.argv[1].lower()
try:
    data = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
nodes = [data.get("Self") or {}] + list((data.get("Peer") or {}).values())
for node in nodes:
    if str(node.get("HostName", "")).lower() != want:
        continue
    for ip in node.get("TailscaleIPs") or []:
        if ":" not in str(ip):
            print(ip)
            raise SystemExit(0)
' "${HOSTNAME}-initrd" 2>/dev/null || true)"
    fi
    if [ -z "$detected" ]; then
        case "${PROFILE:-}" in
            home) detected="100.72.15.120" ;;
            work) detected="100.105.161.58" ;;
        esac
    fi
    TS_INITRD_IP="${TS_INITRD_IP:-$detected}"
}

show_banner() {
    local ip_info="DHCP (Auto IP & DNS)"
    if [ -n "${STATIC_IP:-}" ]; then
        ip_info="Static (${STATIC_IP} / GW: ${GATEWAY})"
    fi

    printf "${GREEN}"
    cat << 'EOF'
  ___  __  __   _   ___  ___ _  ___   __
 / _ \|  \/  | /_\ | _ \/ __| || \ \ / /
| (_) | |\/| |/ _ \|   / (__| __ |\ V / 
 \___/|_|  |_/_/ \_\_|_\\___|_||_| |_|  
EOF
    printf "${NC}"
    printf "${CYAN} Omarchy Early-Boot Remote Unlock & Plymouth Manager${NC}\n"
    printf "================================================================\n"
    printf "${WHITE}▸ Detected Profile:  ${YELLOW}%s${NC}\n" "${PROFILE}"
    printf "${WHITE}▸ Network Interface: ${YELLOW}%s${NC} (Kernel early-boot name)\n" "${INTERFACE}"
    printf "${WHITE}▸ Ethernet Driver:   ${YELLOW}%s${NC}\n" "${DRIVER_MODULE}"
    printf "${WHITE}▸ IP Assignment:     ${YELLOW}%s${NC}\n" "${ip_info}"
    printf "${WHITE}▸ TinySSH Port:      ${YELLOW}%s${NC}\n" "${SSH_PORT}"
    if [ -n "${TS_INITRD_IP:-}" ]; then
        printf "${WHITE}▸ Tailscale initrd:  ${YELLOW}%s (${HOSTNAME}-initrd)${NC}\n" "${TS_INITRD_IP}"
    fi
    printf "================================================================\n\n"
}

# Install packages
install_dependencies() {
    local mode="$1"
    printf "${CYAN}▷ Checking required packages...${NC}\n"

    local pkgs=(mkinitcpio-netconf mkinitcpio-utils)
    if [ "$mode" = "lan" ] || [ "$mode" = "hybrid" ]; then
        pkgs+=(tinyssh mkinitcpio-tinyssh)
    fi

    local missing=()
    for pkg in "${pkgs[@]}"; do
        if ! pacman -Q "$pkg" >/dev/null 2>&1; then
            missing+=("$pkg")
        fi
    done

    if [ ${#missing[@]} -gt 0 ]; then
        printf "${YELLOW}▷ Installing missing packages with pacman: ${missing[*]}${NC}\n"
        pacman -S --needed --noconfirm "${missing[@]}"
    fi

    if [ "$mode" = "tailscale" ] || [ "$mode" = "hybrid" ]; then
        if ! pacman -Q mkinitcpio-tailscale >/dev/null 2>&1; then
            printf "${YELLOW}▷ Package mkinitcpio-tailscale not found. Installing via yay...${NC}\n"
            local real_user="${SUDO_USER:-$USER}"
            su - "${real_user}" -c "yay -S --noconfirm mkinitcpio-tailscale" || {
                printf "${RED}[✗] Failed to install mkinitcpio-tailscale. Please run manually: yay -S mkinitcpio-tailscale${NC}\n"
                exit 1
            }
        fi

        # Check tailscale initrd registration key
        if [ ! -d "/etc/initcpio/tailscale" ] || [ -z "$(ls -A /etc/initcpio/tailscale 2>/dev/null)" ]; then
            printf "\n${YELLOW}⚠️  Tailscale registration key for early boot not found.${NC}\n"
            printf "${CYAN}▷ Starting early-boot node registration with tag:initrd...${NC}\n"
            printf "${WHITE}Please open the following link in a browser and approve it:${NC}\n\n"
            if ! setup-initcpio-tailscale --advertise-tags=tag:initrd; then
                printf "${RED}[✗] Tailscale initrd registration failed. Re-run setup-initcpio-tailscale --advertise-tags=tag:initrd, then install again.${NC}\n"
                exit 1
            fi
            if [[ ! -d /etc/initcpio/tailscale ]] || [[ -z "$(ls -A /etc/initcpio/tailscale 2>/dev/null)" ]]; then
                printf "${RED}[✗] Tailscale initrd registration produced no files in /etc/initcpio/tailscale.${NC}\n"
                exit 1
            fi
            printf "${GREEN}[✓] Tailscale initrd node registered.${NC}\n"
        else
            printf "${GREEN}[✓] Tailscale registration key for early boot found at /etc/initcpio/tailscale.${NC}\n"
        fi
    fi

    printf "${GREEN}[✓] All packages and dependencies are ready.${NC}\n"
}

# Setup TinySSH keys from authorized_keys
setup_tinyssh_keys() {
    printf "${CYAN}▷ Preparing TinySSH authentication keys...${NC}\n"
    mkdir -p "${TINYSSH_DIR}"

    local user_name="${SUDO_USER:-$USER}"
    local user_home
    user_home=$(getent passwd "${user_name}" 2>/dev/null | cut -d: -f6)
    user_home="${user_home:-$HOME}"

    if [ -f "${user_home}/.ssh/authorized_keys" ]; then
        cp "${user_home}/.ssh/authorized_keys" "${TINYSSH_DIR}/root_key"
        chmod 600 "${TINYSSH_DIR}/root_key"
        printf "${GREEN}[✓] Authentication keys written to ${TINYSSH_DIR}/root_key.${NC}\n"
    else
        printf "${RED}[✗] File ${user_home}/.ssh/authorized_keys not found!${NC}\n"
        exit 1
    fi

    if [ ! -d "${TINYSSH_DIR}/sshkeydir" ] || [ -z "$(ls -A "${TINYSSH_DIR}/sshkeydir" 2>/dev/null)" ]; then
        printf "${CYAN}▷ Generating TinySSH host keys...${NC}\n"
        tinysshd-makekey "${TINYSSH_DIR}/sshkeydir" 2>/dev/null || true
        printf "${GREEN}[✓] TinySSH host keys created.${NC}\n"
    fi
}

# Configure kernel network parameters via Omarchy's boot-stack helper
# (writes /etc/limine-entry-tool.d or /etc/cmdline.d depending on backend)
setup_limine_network() {
    if command -v omarchy-boot-cmdline >/dev/null 2>&1; then
        printf "${CYAN}▷ Setting kernel network parameters via omarchy-boot-cmdline...${NC}\n"
        omarchy-boot-cmdline set remote-unlock "${KERNEL_NET_CMD}"
        printf "${GREEN}[✓] Kernel command line settings registered.${NC}\n"
        return 0
    fi

    printf "${CYAN}▷ Creating kernel network parameter drop-in at ${LIMINE_CONF}...${NC}\n"
    mkdir -p "$(dirname "${LIMINE_CONF}")"
    cat > "${LIMINE_CONF}" << EOF
# Omarchy Early-Boot Network Configuration (Auto-generated)
KERNEL_CMDLINE[default]+=" ${KERNEL_NET_CMD}"
EOF
    printf "${GREEN}[✓] Kernel command line settings registered.${NC}\n"
}

# Setup network driver module drop-in
setup_network_driver() {
    printf "${CYAN}▷ Adding network driver module ${DRIVER_MODULE} to ${MODULES_CONF}...${NC}\n"
    mkdir -p "$(dirname "${MODULES_CONF}")"
    cat > "${MODULES_CONF}" << EOF
# Omarchy Early-Boot Network Driver Module
MODULES+=(${DRIVER_MODULE})
EOF
    printf "${GREEN}[✓] Network driver module registered.${NC}\n"
}

# Custom TinySSH runner on the configured unlock port (default 22457)
setup_tinyssh_custom_port() {
    mkdir -p /etc/initcpio/hooks
    cat > /etc/initcpio/hooks/tinyssh << EOF
#!/usr/bin/ash

run_hook ()
{
  [ -d /dev/pts ] || mkdir -p /dev/pts
  mount -t devpts none /dev/pts 2>/dev/null || mount -t devpts devpts /dev/pts 2>/dev/null || true

  # Ensure interface is up
  [ -e "/sys/class/net/${INTERFACE}" ] && /sbin/ip link set dev "${INTERFACE}" up 2>/dev/null || true

  echo "Starting TinySSH on port ${SSH_PORT}"
  /bin/tcpsvd 0 ${SSH_PORT} /usr/sbin/tinysshd -v /etc/tinyssh/sshkeydir &
  echo "\$!" > /run/tinysshd.pid
}

run_cleanuphook ()
{
  killall tcpsvd 2>/dev/null || true
  umount /dev/pts 2>/dev/null || true
}
EOF
}

# Resilient netconf runner that waits for physical link carrier and directly configures IP
setup_netconf_carrier_wait() {
    printf "${CYAN}▷ Creating resilient netconf hook with direct NIC setup at ${HOOK_NETCONF_RUN}...${NC}\n"
    mkdir -p /etc/initcpio/hooks
    cat > "${HOOK_NETCONF_RUN}" << 'EOF'
#!/usr/bin/ash

# Auto-detect which ethernet device is physically present and has cable carrier
find_and_prepare_eth() {
    local target=""
    # Check potential names (eno1, eth0, or any non-virtual/non-wifi ethernet)
    for iface in /sys/class/net/*; do
        local name="${iface##*/}"
        [ "$name" = "lo" ] && continue
        [ -e "$iface/wireless" ] && continue
        case "$name" in
            wl*|ww*|docker*|br-*|veth*|wg*|tailscale*) continue ;;
        esac

        # Set administrative link UP
        /sbin/ip link set dev "$name" up 2>/dev/null || true

        # Wait up to 6 seconds for carrier Handshake
        local count=0
        while [ $count -lt 6 ]; do
            if [ -f "$iface/carrier" ] && [ "$(cat "$iface/carrier" 2>/dev/null)" = "1" ]; then
                target="$name"
                break 2
            fi
            sleep 1
            count=$((count + 1))
        done
        [ -z "$target" ] && target="$name"
    done

    echo "${target:-eno1}"
}

configure_device ()
{
    local line i address netmask gateway dns0 dns1 rootserver rootpath defaultrootpath defaultserver

    : > /ip_opts

    if [ -n "${ip_dev}" ]; then
        # Parse standard ip= fields: client-ip:server-ip:gw-ip:netmask:hostname:device:autoconf:dns0:dns1
        local parsed_client parsed_server parsed_gw parsed_mask parsed_host parsed_dev parsed_proto
        parsed_client="$(echo "${ip_dev}" | cut -d: -f1)"
        parsed_server="$(echo "${ip_dev}" | cut -d: -f2)"
        parsed_gw="$(echo "${ip_dev}" | cut -d: -f3)"
        parsed_mask="$(echo "${ip_dev}" | cut -d: -f4)"
        parsed_host="$(echo "${ip_dev}" | cut -d: -f5)"
        parsed_dev="$(echo "${ip_dev}" | cut -d: -f6)"
        parsed_proto="$(echo "${ip_dev}" | cut -d: -f7)"

        # Find active physical device with link carrier
        local active_dev
        active_dev="$(find_and_prepare_eth)"
        [ -n "$active_dev" ] && parsed_dev="$active_dev"
        [ -z "$parsed_dev" ] && parsed_dev="eno1"

        echo "Configuring network on interface ${parsed_dev}..."

        # If static IP parameters are present, configure directly using /sbin/ip
        if [ -n "${parsed_client}" ] && [ "${parsed_proto}" != "dhcp" ]; then
            local prefix="24"
            [ "${parsed_mask}" = "255.255.255.0" ] && prefix="24"
            [ "${parsed_mask}" = "255.255.0.0" ] && prefix="16"

            /sbin/ip addr flush dev "${parsed_dev}" 2>/dev/null || true
            /sbin/ip addr add "${parsed_client}/${prefix}" dev "${parsed_dev}" 2>/dev/null || true
            /sbin/ip link set dev "${parsed_dev}" up 2>/dev/null || true
            [ -n "${parsed_gw}" ] && /sbin/ip route replace default via "${parsed_gw}" dev "${parsed_dev}" 2>/dev/null || true

            mkdir -p /etc
            {
                [ -n "${parsed_gw}" ] && echo "nameserver ${parsed_gw}"
                echo "nameserver 1.1.1.1"
                echo "nameserver 8.8.8.8"
            } > /etc/resolv.conf

            echo "address=${parsed_client}" >> /ip_opts
            echo "netmask=${parsed_mask}" >> /ip_opts
            echo "gateway=${parsed_gw}" >> /ip_opts
            echo "device=${parsed_dev}" >> /ip_opts
            echo "${parsed_dev}" >> /ip_devices

            echo "IP-Config: ${parsed_dev} configured statically: ${parsed_client}/${prefix} (GW: ${parsed_gw})"
            return 0
        fi

        # Otherwise fallback to ipconfig for DHCP
        if [ -n "$netconf_timeout" ]; then
            ipconfig_cmd="ipconfig -t $netconf_timeout ip=${ip_dev}"
        else
            ipconfig_cmd="ipconfig ip=${ip_dev}"
        fi

        $ipconfig_cmd | while read line; do
            if [ "${line#"IP-Config:"}" != "${line}" ]; then
                continue
            fi

            line="$(echo ${line} | sed -e 's/ :/:/g;s/: /=/g')"

            for i in ${line}; do
                case "${i}" in
                    address=*)
                        echo "${i}" >> /ip_opts
                        ;;
                    netmask=*)
                        echo "${i}" >> /ip_opts
                        ;;
                    gateway=*)
                        echo "${i}" >> /ip_opts
                        ;;
                    dns0=*)
                        echo "${i}" >> /ip_opts
                        ;;
                    dns1=*)
                        echo "${i}" >> /ip_opts
                        ;;
                    rootserver=*)
                        echo "${i}" >> /ip_opts
                        ;;
                    rootpath=*)
                        echo "${i}" >> /ip_opts
                        ;;
                esac
            done
        done

        echo "device=${parsed_dev}" >> /ip_opts
        echo "${parsed_dev}" >> /ip_devices

        . /ip_opts
        echo "IP-Config: ${device}: ${address}/${netmask}"
        echo "IP-Config: ${device}: gw: ${gateway}    dns0: ${dns0}    dns1: ${dns1}"

        return 0
    fi
}

run_hook ()
{
  : > /ip_devices

  if [ -z "${ip}" -a -n "${nfsaddrs}" ]; then
    ip="${nfsaddrs}"
  fi

  if [ -n "${ip}" ]; then
      case ${ip} in
          ip=*)
              for ip_dev in $(echo ${ip} | sed -e 's/ip=/\n/g' | sed -e 's/:$//g' | sed '/^$/d'); do
                  configure_device
              done
              ;;
          *)
              ip_dev="${ip}"
              configure_device
              ;;
      esac
  fi

  # set link up for lo
  /sbin/ip link set up lo
}

run_cleanuphook ()
{
    for device in $(cat /ip_devices); do
        /sbin/ip addr flush dev "$device" 2>/dev/null || true
        /sbin/ip link set down "$device" 2>/dev/null || true
    done

    # set ip link down for lo
    /sbin/ip link set down lo
}
EOF
    printf "${GREEN}[✓] Custom netconf hook registered.${NC}\n"
}

# Hook Drop-in
setup_mkinitcpio_hooks_dropin() {
    local mode="$1"
    printf "${CYAN}▷ Creating mkinitcpio hooks drop-in at ${HOOKS_CONF}...${NC}\n"
    mkdir -p "$(dirname "${HOOKS_CONF}")"

    local unlock_chain="netconf"
    if [ "$mode" = "tailscale" ]; then
        unlock_chain="netconf tailscale encryptssh remote-unlock"
    elif [ "$mode" = "hybrid" ]; then
        setup_tinyssh_custom_port
        unlock_chain="netconf tinyssh tailscale encryptssh remote-unlock"
    else
        setup_tinyssh_custom_port
        unlock_chain="netconf tinyssh encryptssh remote-unlock"
    fi

    cat > "${HOOKS_CONF}" << EOF
# Omarchy Early-Boot Remote Unlock Hooks Drop-in
_earlyboot_hooks=()
for _h in "\${HOOKS[@]}"; do
  # Skip hooks that will be re-added as part of unlock_chain
  case "\$_h" in
    netconf|tinyssh|tailscale|remote-unlock) continue ;;
    encrypt|encryptssh)
      _earlyboot_hooks+=(${unlock_chain})
      ;;
    *)
      _earlyboot_hooks+=("\$_h")
      ;;
  esac
done
HOOKS=("\${_earlyboot_hooks[@]}")
unset _earlyboot_hooks _h
EOF
    printf "${GREEN}[✓] Hook drop-in configured: (${unlock_chain})${NC}\n"
}

# Setup remote-unlock runtime & install hook (splash status panel + resilient shell)
setup_remote_unlock_hook() {
    local mode="$1"
    printf "${CYAN}▷ Creating remote unlock status and handler hook in initcpio...${NC}\n"
    mkdir -p /etc/initcpio/hooks /etc/initcpio/install

    local lan_enabled="false" ts_enabled="false" ts_port_flag=""
    case "$mode" in
        lan)       lan_enabled="true" ;;
        tailscale) ts_enabled="true" ;;
        hybrid)    lan_enabled="true"; ts_enabled="true" ;;
    esac

    # 1. Runtime Hook: live multi-line status on the Omarchy lock screen and
    #    secure-unlock flag handoff to the real root.
    cat > "${HOOK_REMOTE_UNLOCK_RUN}" << 'EOF'
#!/usr/bin/ash

_remote_unlock_net_ready ()
{
    /sbin/ip -4 -o addr show scope global 2>/dev/null | grep -q 'inet '
}

# Verify the TinySSH listener itself: live tcpsvd process plus a real LISTEN
# socket on the configured port (not just a PID file or an IP address).
_remote_unlock_lan_ready ()
{
    [ -r /run/tinysshd.pid ] || return 1
    pid=$(cat /run/tinysshd.pid 2>/dev/null)
    [ -n "$pid" ] && [ -d "/proc/$pid" ] || return 1
    [ -r "/proc/$pid/comm" ] || return 1
    cmdname=$(cat "/proc/$pid/comm" 2>/dev/null)
    case "$cmdname" in tcpsvd*) ;; *) return 1 ;; esac
    state=$(awk '{print $3}' "/proc/$pid/stat" 2>/dev/null)
    [ "$state" != "Z" ] || return 1
    hex="{{SSH_PORT_HEX}}"
    for table in /proc/net/tcp /proc/net/tcp6; do
        [ -r "$table" ] || continue
        while read -r _slot local_addr _rem _st _rest; do
            case "$local_addr" in
                *:"$hex")
                    [ "$_st" = "0A" ] && return 0
                    ;;
            esac
        done < "$table"
    done
    return 1
}

# Verify the Tailscale daemon is alive, has created its control socket and
# holds active network sockets. If the CLI is bundled, also require a real
# Tailscale IPv4 address from the daemon.
_remote_unlock_ts_ready ()
{
    [ -r /run/tailscaled.pid ] || return 1
    pid=$(cat /run/tailscaled.pid 2>/dev/null)
    [ -n "$pid" ] && [ -d "/proc/$pid" ] || return 1
    [ -r "/proc/$pid/comm" ] || return 1
    cmdname=$(cat "/proc/$pid/comm" 2>/dev/null)
    case "$cmdname" in tailscaled*) ;; *) return 1 ;; esac
    state=$(awk '{print $3}' "/proc/$pid/stat" 2>/dev/null)
    [ "$state" != "Z" ] || return 1
    [ -e /run/tailscale/tailscaled.sock ] || return 1
    ls -l "/proc/$pid/fd" 2>/dev/null | grep -q 'socket:\[' || return 1
    if command -v tailscale >/dev/null 2>&1; then
        ts_ip=$(tailscale --socket=/run/tailscale/tailscaled.sock ip -4 2>/dev/null | head -n1)
        [ -n "$ts_ip" ] || return 1
    fi
    return 0
}

_start_remote_unlock_monitor ()
{
    [ -f "/run/remote-unlock-monitor.pid" ] && return 0
    echo "$$" > /run/remote-unlock-monitor.pid

    (
        last_msg=""
        emit_status ()
        {
            if command -v plymouth >/dev/null 2>&1 && plymouth --ping 2>/dev/null; then
                plymouth display-message --text="$1" 2>/dev/null || true
            fi
        }

        net=0; lan=0; ts=0; ready=0
        # Loop dynamically until the LUKS volume is open; no arbitrary timeout.
        while :; do
            cryptname=$(cat /.cryptname 2>/dev/null || echo root)
            [ -e "/dev/mapper/${cryptname}" ] || [ -f "/.done" ] && break

            net=0; lan=0; ts=0
            _remote_unlock_net_ready && net=1
            if [ "{{LAN_ENABLED}}" = "true" ]; then
                _remote_unlock_lan_ready && lan=1
            fi
            if [ "{{TS_ENABLED}}" = "true" ]; then
                _remote_unlock_ts_ready && ts=1
            fi

            lan_ok="$lan"
            [ "{{LAN_ENABLED}}" = "true" ] || lan_ok=1
            ts_ok="$ts"
            [ "{{TS_ENABLED}}" = "true" ] || ts_ok=1
            ready=0
            if [ "$net" = "1" ] && [ "$lan_ok" = "1" ] && [ "$ts_ok" = "1" ]; then
                ready=1
            fi

            msg="OMARCHY_REMOTE_UNLOCK v1 net=${net} lan_enabled={{LAN_ENABLED_NUM}} lan=${lan} ts_enabled={{TS_ENABLED_NUM}} ts=${ts} ready=${ready} unlocked=0 secure=0"
            # Anti-flicker: only update the splash when content actually changes.
            if [ "${msg}" != "${last_msg}" ]; then
                emit_status "${msg}"
                last_msg="${msg}"
            fi
            sleep 1
        done

        secure=0
        [ -f "/run/luks-remote-unlock" ] && secure=1
        emit_status "OMARCHY_REMOTE_UNLOCK v1 net=${net} lan_enabled={{LAN_ENABLED_NUM}} lan=${lan} ts_enabled={{TS_ENABLED_NUM}} ts=${ts} ready=${ready} unlocked=1 secure=${secure}"
    ) &
}

run_earlyhook ()
{
    _start_remote_unlock_monitor
}

run_hook ()
{
    _start_remote_unlock_monitor
}

run_latehook ()
{
    # Carry the secure-unlock flag to the real root. /run is a fresh tmpfs
    # under systemd, so the flag lives in /var/lib for the boot-time guard
    # service, which consumes and removes it.
    if [ -f "/run/luks-remote-unlock" ]; then
        mkdir -p /sysroot/var/lib/omarchy-earlyboot 2>/dev/null || true
        : > /sysroot/var/lib/omarchy-earlyboot/luks-remote-unlock 2>/dev/null || true
    fi
    rm -f /sysroot/run/luks-remote-unlock 2>/dev/null || true
}
EOF

    # 2. Install Hook: resilient cryptsetup_shell + initramfs-only splash patch
    cat > "${HOOK_REMOTE_UNLOCK_INSTALL}" << 'EOF'
#!/bin/bash
build() {
    # Bundle coreutils helpers needed by cryptsetup_shell in minimal initramfs
    add_binary "stty"
    add_binary "rm"
    add_binary "mkdir"

    add_file - /bin/cryptsetup_shell 0755 < <(
        cat << 'INSIDE_SHELL'
#!/bin/sh
if [ ! -c "/dev/mapper/control" ]; then
    echo "Encryption control device not ready. Please wait..."
    exit 1
fi

cryptdev="$(cat /.cryptdev 2>/dev/null)"
cryptname="$(cat /.cryptname 2>/dev/null)"
cryptargs="$(cat /.cryptargs 2>/dev/null)"

if [ -z "$cryptdev" ] || [ -z "$cryptname" ]; then
    echo "Encryption metadata not found in initramfs."
    exit 1
fi

if [ -b "/dev/mapper/${cryptname}" ]; then
    echo "Volume '${cryptname}' is already unlocked."
    exit 0
fi

echo ""
echo "=========================================================="
echo " Omarchy Early-Boot Remote Disk Unlock (LUKS)"
echo " Target: ${cryptdev} -> /dev/mapper/${cryptname}"
echo " Enter the LUKS passphrase to unlock the system."
echo " Type 'shell' or '!shell' to open an emergency recovery shell."
echo "=========================================================="
echo ""

max_attempts=3
attempt=1

while [ $attempt -le $max_attempts ]; do
    printf "Enter LUKS passphrase (attempt %d/%d): " "$attempt" "$max_attempts"
    if [ -t 0 ]; then
        stty -echo 2>/dev/null || true
    fi
    if ! IFS= read -r pass; then
        [ -t 0 ] && stty echo 2>/dev/null || true
        echo ""
        echo "[✗] Input closed before a passphrase was received."
        exit 1
    fi
    if [ -t 0 ]; then
        stty echo 2>/dev/null || true
    fi
    echo ""

    if [ "$pass" = "shell" ] || [ "$pass" = "!shell" ]; then
        echo "Opening emergency recovery shell. Type 'exit' to return to the unlock prompt."
        /bin/sh
        continue
    fi

    if [ -z "$pass" ]; then
        continue
    fi

    if printf '%s' "$pass" | cryptsetup open --type luks --test-passphrase "$cryptdev" $cryptargs --key-file=- ; then
        echo ""
        echo "[✓] Passphrase accepted. Select boot mode:"
        echo "  [1] Secure  (skip desktop autologin - default)"
        echo "  [2] Normal  (autologin to desktop)"
        printf "Boot mode [1/2] (default 1): "
        IFS= read -r boot_mode || boot_mode=""
        mkdir -p /run
        case "$boot_mode" in
            2|n|N|normal|Normal)
                rm -f /run/luks-remote-unlock
                echo "Mode: Normal (autologin enabled)."
                ;;
            *)
                : > /run/luks-remote-unlock
                echo "Mode: Secure (autologin disabled at the login screen)."
                ;;
        esac

        if printf '%s' "$pass" | cryptsetup open --type luks "$cryptdev" "$cryptname" $cryptargs --key-file=- ; then
            echo > /.done
            killall -q cryptsetup 2>/dev/null || true
            echo "[✓] Disk unlocked. Boot continues..."
            exit 0
        else
            echo "[✗] Failed to open the LUKS volume."
            attempt=$((attempt + 1))
        fi
    else
        echo "[✗] Passphrase rejected."
        attempt=$((attempt + 1))
    fi
done

echo ""
echo "[✗] $max_attempts failed passphrase attempts."
echo "Spawning emergency rescue shell..."
exec /bin/sh
INSIDE_SHELL
    )

    # Older Plymouth-theme boot splash fallback (Omarchy before omarchy-splash).
    if [[ -f "${BUILDROOT}/usr/share/plymouth/themes/omarchy/omarchy.script" ]]; then
        sed -i 's/message_sprite.SetPosition(10, 10, 10000);/message_sprite.SetPosition(10, 10, 20000);/' \
            "${BUILDROOT}/usr/share/plymouth/themes/omarchy/omarchy.script"
    fi

    # Start the status monitor and shorten the local prompt while the remote hook is active.
    if [[ -f "${BUILDROOT}/hooks/encryptssh" ]]; then
        sed -i 's/--prompt="A password is required to access the \${cryptname} volume"/--prompt="Enter password or remote unlock via SSH (LAN or Tailscale)"/' "${BUILDROOT}/hooks/encryptssh"
    fi

    # Omarchy 4.6+ draws the lock screen with omarchy-splash (Quickshell QML).
    # Patch only the initramfs copy; the real root's login greeter stays untouched.
    local splash_dir="${BUILDROOT}/usr/lib/omarchy-splash/ui"
    if [[ -d "${splash_dir}" && -f "${splash_dir}/Splash.qml" ]]; then
        if command -v python3 >/dev/null 2>&1; then
            python3 - "${splash_dir}" << 'PATCH_SPLASH'
import pathlib
import sys

splash_dir = pathlib.Path(sys.argv[1])
qml_path = splash_dir / "Splash.qml"
text = qml_path.read_text()

marker = "omarchy-earlyboot-remote-unlock"
if marker in text:
    raise SystemExit(0)

old_message = """  // A boot hook's message, under the field or the bar.
  Text {
    x: (parent.width - width) / 2
    y: field.y + field.height + 24
    width: Math.min(implicitWidth, parent.width - 80)
    text: window.shell.message ?? ""
    textFormat: Text.PlainText
    elide: Text.ElideRight
    font.family: mono.name
    font.pixelSize: 16
    color: window.colors.foreground
  }
"""

new_message = r"""  // omarchy-earlyboot-remote-unlock: verified boot-stage checklist card.
  Rectangle {
    id: remoteUnlockCard
    readonly property string rawMessage: window.shell.message ?? ""
    readonly property var parsedStatus: {
      var raw = rawMessage.trim()
      if (raw.indexOf("OMARCHY_REMOTE_UNLOCK ") !== 0) return null
      var parts = raw.split(" ")
      var map = {}
      for (var i = 0; i < parts.length; i++) {
        var kv = parts[i].split("=")
        if (kv.length >= 2) map[kv[0]] = kv.slice(1).join("=")
      }
      return map
    }
    readonly property bool structured: parsedStatus !== null
    readonly property bool netDone: structured && parsedStatus.net === "1"
    readonly property bool lanEnabled: structured && parsedStatus.lan_enabled === "1"
    readonly property bool lanDone: structured && parsedStatus.lan === "1"
    readonly property bool tsEnabled: structured && parsedStatus.ts_enabled === "1"
    readonly property bool tsDone: structured && parsedStatus.ts === "1"
    readonly property bool unlocked: structured && parsedStatus.unlocked === "1"
    readonly property bool secureBoot: structured && parsedStatus.secure === "1"
    readonly property bool ready: structured && parsedStatus.ready === "1"
    readonly property string title: {
      if (!structured) return rawMessage.split("\n")[0]
      if (unlocked) return "Disk unlocked - continuing boot"
      if (ready) return "Ready for remote unlock"
      if (!netDone) return "Waiting for network"
      if (lanEnabled && !lanDone && tsEnabled && !tsDone) return "Waiting for TinySSH and Tailscale"
      if (lanEnabled && !lanDone) return "Waiting for TinySSH listener"
      if (tsEnabled && !tsDone) return "Waiting for Tailscale"
      return "Preparing remote unlock"
    }
    readonly property string subtitle: {
      if (!structured) return ""
      if (unlocked) return secureBoot ? "Secure mode - autologin disabled" : "Normal mode - autologin enabled"
      if (ready) return "Listening endpoints verified"
      return "Steps tick when each service is verified"
    }
    readonly property string pendingColor: Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.5))

    visible: rawMessage !== ""
    width: Math.min(parent.width - 64, 600)
    height: remotePanel.implicitHeight + 36
    x: (parent.width - width) / 2
    y: field.y + field.height + 22
    radius: 16
    clip: true
    color: Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.055))
    border.width: 1
    border.color: Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.16))

    Rectangle {
      anchors.top: parent.top
      anchors.left: parent.left
      anchors.right: parent.right
      height: 2
      color: Qt.tint(window.colors.background, Qt.alpha(window.colors.accent, 0.55))
    }

    Column {
      id: remotePanel
      x: 20
      y: 18
      width: parent.width - 40
      spacing: 11

      Row {
        spacing: 10
        width: parent.width

        Rectangle {
          width: 10
          height: 10
          radius: 5
          anchors.verticalCenter: parent.verticalCenter
          color: (remoteUnlockCard.ready || remoteUnlockCard.unlocked)
            ? window.colors.accent
            : Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.55))
        }

        Text {
          anchors.verticalCenter: parent.verticalCenter
          text: "REMOTE UNLOCK"
          textFormat: Text.PlainText
          font.family: mono.name
          font.pixelSize: 12
          font.weight: Font.DemiBold
          font.letterSpacing: 1.3
          color: Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.62))
        }
      }

      Text {
        width: parent.width
        text: remoteUnlockCard.title
        textFormat: Text.PlainText
        wrapMode: Text.WordWrap
        font.family: mono.name
        font.pixelSize: 18
        font.weight: Font.DemiBold
        color: window.colors.foreground
      }

      Text {
        width: parent.width
        visible: remoteUnlockCard.subtitle !== ""
        text: remoteUnlockCard.subtitle
        textFormat: Text.PlainText
        wrapMode: Text.WordWrap
        font.family: mono.name
        font.pixelSize: 13
        color: Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.62))
      }

      Rectangle {
        width: parent.width
        height: 1
        visible: remoteUnlockCard.structured
        color: Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.12))
      }

      Row {
        width: parent.width
        spacing: 10
        visible: remoteUnlockCard.structured

        Text {
          width: 18
          text: remoteUnlockCard.netDone ? "✓" : "○"
          font.family: mono.name
          font.pixelSize: 15
          color: remoteUnlockCard.netDone ? window.colors.accent : remoteUnlockCard.pendingColor
        }
        Text {
          width: 132
          text: "Network"
          font.family: mono.name
          font.pixelSize: 14
          color: remoteUnlockCard.netDone ? window.colors.foreground : Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.6))
        }
        Text {
          text: remoteUnlockCard.netDone ? "verified" : "waiting"
          font.family: mono.name
          font.pixelSize: 13
          color: remoteUnlockCard.netDone ? window.colors.accent : remoteUnlockCard.pendingColor
        }
      }

      Row {
        width: parent.width
        spacing: 10
        visible: remoteUnlockCard.structured && remoteUnlockCard.lanEnabled

        Text {
          width: 18
          text: remoteUnlockCard.lanDone ? "✓" : "○"
          font.family: mono.name
          font.pixelSize: 15
          color: remoteUnlockCard.lanDone ? window.colors.accent : remoteUnlockCard.pendingColor
        }
        Text {
          width: 132
          text: "LAN TinySSH"
          font.family: mono.name
          font.pixelSize: 14
          color: remoteUnlockCard.lanDone ? window.colors.foreground : Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.6))
        }
        Text {
          text: remoteUnlockCard.lanDone ? "listener verified" : "waiting"
          font.family: mono.name
          font.pixelSize: 13
          color: remoteUnlockCard.lanDone ? window.colors.accent : remoteUnlockCard.pendingColor
        }
      }

      Row {
        width: parent.width
        spacing: 10
        visible: remoteUnlockCard.structured && remoteUnlockCard.tsEnabled

        Text {
          width: 18
          text: remoteUnlockCard.tsDone ? "✓" : "○"
          font.family: mono.name
          font.pixelSize: 15
          color: remoteUnlockCard.tsDone ? window.colors.accent : remoteUnlockCard.pendingColor
        }
        Text {
          width: 132
          text: "Tailscale"
          font.family: mono.name
          font.pixelSize: 14
          color: remoteUnlockCard.tsDone ? window.colors.foreground : Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.6))
        }
        Text {
          text: remoteUnlockCard.tsDone ? "daemon verified" : "waiting"
          font.family: mono.name
          font.pixelSize: 13
          color: remoteUnlockCard.tsDone ? window.colors.accent : remoteUnlockCard.pendingColor
        }
      }

      Row {
        width: parent.width
        spacing: 10
        visible: remoteUnlockCard.structured

        Text {
          width: 18
          text: remoteUnlockCard.unlocked ? "✓" : "○"
          font.family: mono.name
          font.pixelSize: 15
          color: remoteUnlockCard.unlocked ? window.colors.accent : remoteUnlockCard.pendingColor
        }
        Text {
          width: 132
          text: "LUKS unlock"
          font.family: mono.name
          font.pixelSize: 14
          color: remoteUnlockCard.unlocked ? window.colors.foreground : Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.6))
        }
        Text {
          text: remoteUnlockCard.unlocked
            ? (remoteUnlockCard.secureBoot ? "done - secure" : "done - normal")
            : "waiting"
          font.family: mono.name
          font.pixelSize: 13
          color: remoteUnlockCard.unlocked ? window.colors.accent : remoteUnlockCard.pendingColor
        }
      }

      Text {
        width: parent.width
        visible: !remoteUnlockCard.structured
        text: remoteUnlockCard.rawMessage
        textFormat: Text.PlainText
        wrapMode: Text.WordWrap
        font.family: mono.name
        font.pixelSize: 14
        color: window.colors.foreground
      }
    }
  }

  // omarchy-earlyboot-power-actions: shutdown and reboot buttons on the unlock screen.
  Item {
    id: powerActions
    readonly property bool active: window.shell.phase === "password"
    property string pending: ""
    property bool busy: false
    property string errorText: ""

    visible: active
    anchors.left: parent.left
    anchors.bottom: parent.bottom
    anchors.margins: 32
    width: 300
    height: pending !== "" ? 126 : 48

    function request(action) {
      if (busy) return
      pending = action
      errorText = ""
      window.shell.showPointer()
    }

    function runPending() {
      if (busy || pending === "") return
      busy = true
      errorText = ""
      powerActionProcess.command = [
        pending === "reboot" ? "/usr/bin/reboot" : "/usr/bin/poweroff",
        "-f"
      ]
      powerActionProcess.running = true
    }

    function cancel() {
      if (busy) return
      pending = ""
      errorText = ""
    }

    function handleKey(key, modifiers, isAutoRepeat) {
      if (!active) return false
      if (key === Qt.Key_F9 && (modifiers & Qt.AltModifier)) {
        if (!isAutoRepeat) request("poweroff")
        return true
      }
      if (key === Qt.Key_F10 && (modifiers & Qt.AltModifier)) {
        if (!isAutoRepeat) request("reboot")
        return true
      }
      if (pending !== "") {
        if (key === Qt.Key_Return || key === Qt.Key_Enter) {
          if (!isAutoRepeat) runPending()
          return true
        }
        if (key === Qt.Key_Escape) {
          if (!isAutoRepeat) cancel()
          return true
        }
        // Do not let the password field change while the confirmation is up.
        return true
      }
      return false
    }

    Process {
      id: powerActionProcess
      onExited: exitCode => {
        powerActions.busy = false
        if (exitCode === 0) {
          powerActions.pending = ""
        } else {
          powerActions.errorText = "Power action failed (" + exitCode + ")"
        }
      }
    }

    Row {
      id: defaultPowerButtons
      visible: powerActions.pending === "" && !powerActions.busy
      anchors.centerIn: parent
      spacing: 12

      Rectangle {
        width: 132
        height: 48
        radius: 10
        color: Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.06))
        border.width: 1
        border.color: Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.24))

        Column {
          anchors.centerIn: parent
          spacing: 2

          Text {
            anchors.horizontalCenter: parent.horizontalCenter
            text: "Shutdown"
            textFormat: Text.PlainText
            font.family: mono.name
            font.pixelSize: 14
            color: window.colors.foreground
          }

          Text {
            anchors.horizontalCenter: parent.horizontalCenter
            text: "Alt+F9"
            textFormat: Text.PlainText
            font.family: mono.name
            font.pixelSize: 11
            color: Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.58))
          }
        }

        MouseArea {
          anchors.fill: parent
          hoverEnabled: true
          cursorShape: Qt.PointingHandCursor
          onEntered: window.shell.showPointer()
          onClicked: powerActions.request("poweroff")
        }
      }

      Rectangle {
        width: 132
        height: 48
        radius: 10
        color: Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.06))
        border.width: 1
        border.color: Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.24))

        Column {
          anchors.centerIn: parent
          spacing: 2

          Text {
            anchors.horizontalCenter: parent.horizontalCenter
            text: "Reboot"
            textFormat: Text.PlainText
            font.family: mono.name
            font.pixelSize: 14
            color: window.colors.foreground
          }

          Text {
            anchors.horizontalCenter: parent.horizontalCenter
            text: "Alt+F10"
            textFormat: Text.PlainText
            font.family: mono.name
            font.pixelSize: 11
            color: Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.58))
          }
        }

        MouseArea {
          anchors.fill: parent
          hoverEnabled: true
          cursorShape: Qt.PointingHandCursor
          onEntered: window.shell.showPointer()
          onClicked: powerActions.request("reboot")
        }
      }
    }

    Rectangle {
      visible: powerActions.pending !== ""
      anchors.fill: parent
      radius: 14
      color: Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.06))
      border.width: 1
      border.color: Qt.tint(window.colors.background, Qt.alpha(window.colors.accent, 0.45))

      Text {
        anchors.horizontalCenter: parent.horizontalCenter
        y: 16
        text: powerActions.errorText !== ""
          ? powerActions.errorText
          : (powerActions.busy
            ? (powerActions.pending === "reboot" ? "Rebooting..." : "Shutting down...")
            : (powerActions.pending === "reboot" ? "Restart this computer?" : "Shut down this computer?"))
        textFormat: Text.PlainText
        font.family: mono.name
        font.pixelSize: 14
        color: powerActions.errorText !== "" ? window.colors.error : window.colors.foreground
      }

      Row {
        anchors.horizontalCenter: parent.horizontalCenter
        y: 52
        spacing: 10
        visible: !powerActions.busy

        Rectangle {
          width: 112
          height: 34
          radius: 8
          color: Qt.tint(window.colors.background, Qt.alpha(window.colors.accent, 0.22))
          border.width: 1
          border.color: Qt.tint(window.colors.background, Qt.alpha(window.colors.accent, 0.55))

          Text {
            anchors.centerIn: parent
            text: "Confirm"
            textFormat: Text.PlainText
            font.family: mono.name
            font.pixelSize: 13
            color: window.colors.foreground
          }

          MouseArea {
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onEntered: window.shell.showPointer()
            onClicked: powerActions.runPending()
          }
        }

        Rectangle {
          width: 112
          height: 34
          radius: 8
          color: Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.06))
          border.width: 1
          border.color: Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.24))

          Text {
            anchors.centerIn: parent
            text: "Cancel"
            textFormat: Text.PlainText
            font.family: mono.name
            font.pixelSize: 13
            color: window.colors.foreground
          }

          MouseArea {
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onEntered: window.shell.showPointer()
            onClicked: powerActions.cancel()
          }
        }
      }

      Text {
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.bottom: parent.bottom
        anchors.bottomMargin: 8
        visible: !powerActions.busy
        text: "Enter confirms / Esc cancels"
        textFormat: Text.PlainText
        font.family: mono.name
        font.pixelSize: 11
        color: Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.55))
      }
    }
  }
"""

if old_message not in text:
    print("omarchy-earlyboot: Splash.qml message block not found; checklist UI patch skipped (update earlyboot-unlock.sh for this Omarchy version)", file=sys.stderr)
    raise SystemExit(0)

text = text.replace(old_message, new_message, 1)
old_keys = """    Keys.onPressed: event => {
      event.accepted = true
      const action = window.password.actionForKey("""
new_keys = """    Keys.onPressed: event => {
      event.accepted = true
      if (powerActions.handleKey(event.key, event.modifiers, event.isAutoRepeat)) return
      const action = window.password.actionForKey("""
if old_keys not in text:
    print("omarchy-earlyboot: Splash.qml key handler not found; shutdown/reboot hotkeys skipped", file=sys.stderr)
else:
    text = text.replace(old_keys, new_keys, 1)
if "import Quickshell.Io" not in text:
    text = text.replace("import Quickshell\n", "import Quickshell\nimport Quickshell.Io\n", 1)
qml_path.write_text(text)
PATCH_SPLASH
        else
            echo "omarchy-earlyboot: python3 is missing during build; skipping Splash.qml UI patch" >&2
        fi
    fi

    add_runscript
}
help() {
    echo "Provides the Omarchy lockscreen remote-unlock checklist, resilient cryptsetup_shell, and hook helpers."
}
EOF

    # Bake profile-specific values into both hook scripts.
    sed -i \
        -e "s|{{SSH_PORT}}|${SSH_PORT}|g" \
        -e "s|{{INTERFACE}}|${INTERFACE}|g" \
        -e "s|{{LAN_ENABLED}}|${lan_enabled}|g" \
        -e "s|{{TS_ENABLED}}|${ts_enabled}|g" \
        -e "s|{{TS_PORT_FLAG}}|${ts_port_flag}|g" \
        -e "s|{{LAN_IP}}|${STATIC_IP:-}|g" \
        -e "s|{{TS_IP}}|${TS_INITRD_IP:-}|g" \
        -e "s|{{SSH_PORT_HEX}}|$(printf '%04X' "${SSH_PORT}")|g" \
        -e "s|{{LAN_ENABLED_NUM}}|$([[ "$lan_enabled" == true ]] && echo 1 || echo 0)|g" \
        -e "s|{{TS_ENABLED_NUM}}|$([[ "$ts_enabled" == true ]] && echo 1 || echo 0)|g" \
        "${HOOK_REMOTE_UNLOCK_RUN}" "${HOOK_REMOTE_UNLOCK_INSTALL}"

    chmod +x "${HOOK_REMOTE_UNLOCK_RUN}" "${HOOK_REMOTE_UNLOCK_INSTALL}"
    printf "${GREEN}[✓] Visual and recovery hooks registered successfully.${NC}\n"
}

# Setup desktop autologin guard for Secure remote unlock
setup_autologin_guard() {
    printf "${CYAN}▷ Configuring autologin guard service for secure remote unlock...${NC}\n"
    mkdir -p "$(dirname "${AUTOLOGIN_SERVICE}")" "$(dirname "${NO_AUTOLOGIN_HELPER}")"
    cat > "${NO_AUTOLOGIN_HELPER}" << 'EOF'
#!/bin/sh
# Consume the one-boot secure remote-unlock flag written by the initramfs,
# then mask the desktop's autologin configuration before greetd/SDDM starts.
set -eu

flag=/var/lib/omarchy-earlyboot/luks-remote-unlock
[ -f "$flag" ] || exit 0
rm -f "$flag"

if [ -f /etc/greetd/config.toml ]; then
    mkdir -p /run/omarchy-earlyboot
    awk '
        /^[[:space:]]*\[initial_session\][[:space:]]*$/ { skip = 1; next }
        /^[[:space:]]*\[/ { skip = 0 }
        !skip { print }
    ' /etc/greetd/config.toml > /run/omarchy-earlyboot/greetd.toml
    mount --bind /run/omarchy-earlyboot/greetd.toml /etc/greetd/config.toml
fi

if [ -f /etc/sddm.conf.d/autologin.conf ]; then
    mount --bind /dev/null /etc/sddm.conf.d/autologin.conf
fi
EOF
    chmod 755 "${NO_AUTOLOGIN_HELPER}"

    cat > "${AUTOLOGIN_SERVICE}" << 'EOF'
[Unit]
Description=Skip desktop autologin after a secure remote LUKS unlock
After=local-fs.target
Before=display-manager.service greetd.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/lib/omarchy-earlyboot/no-autologin

[Install]
WantedBy=graphical.target
EOF
    systemctl daemon-reload
    systemctl enable remote-unlock-no-autologin.service 2>/dev/null || true
    printf "${GREEN}[✓] Guard service enabled.${NC}\n"
}

# Pacman hook for tailscale UKI rebuild
setup_pacman_hook() {
    if pacman -Q mkinitcpio-tailscale >/dev/null 2>&1; then
        mkdir -p "$(dirname "${PACMAN_HOOK}")"
        cat > "${PACMAN_HOOK}" << 'EOF'
[Trigger]
Operation = Install
Operation = Upgrade
Type = Package
Target = tailscale

[Action]
Description = Rebuilding UKI boot images for bundled tailscaled...
When = PostTransaction
Exec = /usr/bin/limine-mkinitcpio
EOF
    fi
}

# Rebuild boot images through Omarchy's boot stack and strip Limine hash mismatches
rebuild_boot_image() {
    if command -v omarchy-boot-rebuild >/dev/null 2>&1; then
        printf "\n${YELLOW}▷ Rebuilding boot images (omarchy-boot-rebuild)...${NC}\n"
        omarchy-boot-rebuild
    elif command -v limine-mkinitcpio >/dev/null 2>&1; then
        printf "\n${YELLOW}▷ Rebuilding boot image (UKI) with limine-mkinitcpio...${NC}\n"
        limine-mkinitcpio
    else
        printf "\n${YELLOW}▷ Rebuilding boot image with mkinitcpio -P...${NC}\n"
        mkinitcpio -P
    fi

    # Fix Limine Hash Mismatch prompt (strip #hash from /boot/limine.conf paths)
    if [ -f "/boot/limine.conf" ]; then
        sed -i -E 's|^( +path: +boot\(\):/[^#]+)#[a-f0-9]+|\1|g' /boot/limine.conf
    fi

    printf "${GREEN}[✓] Boot image and boot configuration rebuilt successfully.${NC}\n"
}

# Clean Uninstall
uninstall() {
    if ! confirm_action "Remove early-boot remote unlock files and rebuild the boot image?"; then
        printf "${YELLOW}Cancelled.${NC}\n"
        return 1
    fi
    printf "${YELLOW}▷ Removing all custom files, hooks, and drop-ins...${NC}\n"

    systemctl disable remote-unlock-no-autologin.service 2>/dev/null || true
    rm -f "${AUTOLOGIN_SERVICE}"
    rm -f "${NO_AUTOLOGIN_HELPER}" /var/lib/omarchy-earlyboot/luks-remote-unlock
    rmdir "$(dirname "${NO_AUTOLOGIN_HELPER}")" 2>/dev/null || true
    rm -f "${HOOKS_CONF}" /etc/mkinitcpio.conf.d/99-earlyboot-unlock.conf
    rm -f "${MODULES_CONF}" /etc/mkinitcpio.conf.d/99-earlyboot-driver.conf /etc/mkinitcpio.conf.d/omarchy_network.conf
    rm -f "${LIMINE_CONF}" "${CMDLINE_CONF}" /etc/limine-entry-tool.d/99-earlyboot-unlock.conf /etc/limine-entry-tool.d/omarchy-network.conf
    rm -f "${HOOK_REMOTE_UNLOCK_INSTALL}"
    rm -f "${HOOK_REMOTE_UNLOCK_RUN}"
    rm -f "${HOOK_NETCONF_RUN}"
    rm -f /etc/initcpio/hooks/tinyssh
    rm -f "${PACMAN_HOOK}"
    rm -rf "${TINYSSH_DIR}"

    systemctl daemon-reload
    printf "${GREEN}[✓] All custom drop-ins and settings removed.${NC}\n"

    rebuild_boot_image
    printf "\n${GREEN}================================================================${NC}\n"
    printf "${GREEN}✓ System restored 100% to Omarchy factory defaults.${NC}\n"
    printf "${GREEN}================================================================${NC}\n"
}

# --- Read-only status helpers ---------------------------------------------

# Use passwordless sudo non-interactively for root-only boot inspection.
status_can_sudo() {
    [[ "$EUID" -eq 0 ]] && return 0
    sudo -n true 2>/dev/null
}

path_mtime() {
    local path="$1"
    if [[ -e "$path" && -r "$path" ]]; then
        stat -c %Y "$path" 2>/dev/null && return 0
    fi
    if [[ "$EUID" -ne 0 ]] && status_can_sudo; then
        sudo -n stat -c %Y "$path" 2>/dev/null && return 0
    fi
    return 1
}

path_exists_status() {
    local path="$1"
    [[ -e "$path" ]] && return 0
    if [[ "$EUID" -ne 0 ]] && status_can_sudo; then
        sudo -n test -e "$path" 2>/dev/null && return 0
    fi
    return 1
}

dir_has_entries_status() {
    local path="$1"
    if [[ -d "$path" && -r "$path" ]]; then
        [[ -n "$(ls -A "$path" 2>/dev/null || true)" ]]
        return $?
    fi
    if [[ "$EUID" -ne 0 ]] && status_can_sudo; then
        local out
        out="$(sudo -n sh -c 'ls -A "$1" 2>/dev/null' sh "$path" 2>/dev/null || true)"
        [[ -n "$out" ]]
        return $?
    fi
    return 2
}

list_boot_images() {
    if [[ "$EUID" -eq 0 || -r /boot ]]; then
        local f
        for f in /boot/EFI/Linux/*.efi /boot/initramfs-linux*.img; do
            [[ -f "$f" ]] && printf '%s\n' "$f"
        done
        return 0
    fi
    if status_can_sudo; then
        sudo -n sh -c 'for f in /boot/EFI/Linux/*.efi /boot/initramfs-linux*.img; do [ -f "$f" ] && printf "%s\n" "$f"; done' 2>/dev/null || true
    fi
}

list_image_contents() {
    local image="$1"
    command -v lsinitcpio >/dev/null 2>&1 || return 1
    if [[ "$EUID" -eq 0 ]]; then
        lsinitcpio "$image" 2>/dev/null
    elif status_can_sudo; then
        sudo -n lsinitcpio "$image" 2>/dev/null
    else
        return 1
    fi
}

# Read-only status report
status_patch() {
    detect_profile
    detect_tailscale_initrd_ip

    local rc=0
    local installed_mode=""
    local any_present=0
    local path

    printf "${BLUE}Early-boot remote unlock${NC} (${PROFILE} profile, TinySSH port ${SSH_PORT})\n"
    printf "  Profile: %s | Interface: %s | IP: %s | Port: %s\n" \
        "$PROFILE" "$INTERFACE" "${STATIC_IP:-DHCP}" "$SSH_PORT"

    for path in "$HOOKS_CONF" "$MODULES_CONF" "$LIMINE_CONF" "$CMDLINE_CONF" "$AUTOLOGIN_SERVICE" \
                "$NO_AUTOLOGIN_HELPER" "$HOOK_REMOTE_UNLOCK_INSTALL" "$HOOK_REMOTE_UNLOCK_RUN"; do
        path_exists_status "$path" && any_present=1
    done

    if [[ "$any_present" -eq 0 ]]; then
        printf "  ${YELLOW}Status: NOT INSTALLED${NC} (run: cm patch earlyboot-unlock)\n"
        return 1
    fi

    installed_mode="$(current_installed_mode || true)"
    if [[ -n "$installed_mode" ]]; then
        printf "  ${GREEN}✓${NC} installed mode: %s\n" "$installed_mode"
    else
        printf "  ${RED}✗${NC} installed mode: hooks drop-in missing or unrecognized\n"
        rc=1
    fi

    check_file() {
        local label="$1" file="$2"
        if path_exists_status "$file"; then
            printf "  ${GREEN}✓${NC} %s\n" "$label"
        else
            printf "  ${RED}✗${NC} %s missing (%s)\n" "$label" "$file"
            return 1
        fi
    }

    check_file "mkinitcpio hooks drop-in" "$HOOKS_CONF" || rc=1
    check_file "network driver drop-in" "$MODULES_CONF" || rc=1
    if path_exists_status "$CMDLINE_CONF" || path_exists_status "$LIMINE_CONF"; then
        printf "  ${GREEN}✓${NC} network cmdline drop-in\n"
    else
        printf "  ${RED}✗${NC} network cmdline drop-in missing (%s or %s)\n" "$CMDLINE_CONF" "$LIMINE_CONF"
        rc=1
    fi
    check_file "remote-unlock runtime hook" "$HOOK_REMOTE_UNLOCK_RUN" || rc=1
    check_file "remote-unlock install hook" "$HOOK_REMOTE_UNLOCK_INSTALL" || rc=1
    check_file "netconf carrier hook" "$HOOK_NETCONF_RUN" || rc=1
    check_file "autologin guard helper" "$NO_AUTOLOGIN_HELPER" || rc=1
    check_file "autologin guard service" "$AUTOLOGIN_SERVICE" || rc=1

    if command -v systemctl >/dev/null 2>&1; then
        if systemctl is-enabled remote-unlock-no-autologin.service >/dev/null 2>&1; then
            printf "  ${GREEN}✓${NC} autologin guard service enabled\n"
        else
            printf "  ${RED}✗${NC} autologin guard service not enabled\n"
            rc=1
        fi
    fi

    case "$installed_mode" in
        lan|hybrid)
            check_file "TinySSH hook" "/etc/initcpio/hooks/tinyssh" || rc=1
            check_file "TinySSH authorized keys" "${TINYSSH_DIR}/root_key" || rc=1
            local keydir_state=0
            dir_has_entries_status "${TINYSSH_DIR}/sshkeydir" || keydir_state=$?
            if [[ "$keydir_state" -eq 0 ]]; then
                printf "  ${GREEN}✓${NC} TinySSH host keys present\n"
            elif [[ "$keydir_state" -eq 2 ]]; then
                printf "  ${YELLOW}!${NC} TinySSH host keys present (root-only; not verifiable without sudo)\n"
            else
                printf "  ${RED}✗${NC} TinySSH host keys empty or missing\n"
                rc=1
            fi
            ;;
    esac

    case "$installed_mode" in
        tailscale|hybrid)
            if [[ ! -d /etc/initcpio/tailscale ]]; then
                printf "  ${RED}✗${NC} /etc/initcpio/tailscale registration key missing\n"
                rc=1
            else
                local reg_state=0
                dir_has_entries_status /etc/initcpio/tailscale || reg_state=$?
                if [[ "$reg_state" -eq 0 ]]; then
                    printf "  ${GREEN}✓${NC} Tailscale initrd registration key present\n"
                elif [[ "$reg_state" -eq 2 ]]; then
                    printf "  ${YELLOW}!${NC} Tailscale initrd registration dir present (root-only; not verifiable without sudo)\n"
                else
                    printf "  ${RED}✗${NC} Tailscale initrd registration key empty\n"
                    rc=1
                fi
            fi
            printf "  ${GREEN}✓${NC} Tailscale initrd node: %s (%s)\n" "${HOSTNAME}-initrd" "${TS_INITRD_IP:-unknown}"
            if command -v pacman >/dev/null 2>&1 && pacman -Q mkinitcpio-tailscale >/dev/null 2>&1; then
                check_file "pacman tailscale rebuild hook" "$PACMAN_HOOK" || rc=1
            else
                printf "  ${YELLOW}!${NC} mkinitcpio-tailscale package not installed\n"
                rc=1
            fi
            ;;
    esac

    # Cross-check the port and keyfile expected by wk.
    local user_home wk_path wk_port key_file
    user_home="$(get_user_home)"
    user_home="${user_home:-$HOME}"
    wk_path="${user_home}/.config/scripts/wk"
    if [[ -f "$wk_path" ]]; then
        wk_port="$(sed -n 's/^UNLOCK_PORT="\${UNLOCK_PORT:-\([0-9][0-9]*\)}".*/\1/p' "$wk_path" | head -n1)"
        if [[ -z "$wk_port" ]]; then
            wk_port="$(sed -n 's/^UNLOCK_PORT="${UNLOCK_PORT:-\([0-9][0-9]*\)}".*/\1/p' "$wk_path" | head -n1)"
        fi
        if [[ -n "$wk_port" && "$wk_port" != "$SSH_PORT" ]]; then
            printf "  ${RED}✗${NC} port mismatch: wk expects %s, installer configured %s\n" "$wk_port" "$SSH_PORT"
            rc=1
        elif [[ -n "$wk_port" ]]; then
            printf "  ${GREEN}✓${NC} port matches wk (%s)\n" "$wk_port"
        else
            printf "  ${YELLOW}!${NC} could not read UNLOCK_PORT from %s\n" "$wk_path"
        fi
    else
        printf "  ${YELLOW}!${NC} wk script not found at %s\n" "$wk_path"
    fi

    if [[ "$PROFILE" == home || "$PROFILE" == work ]]; then
        key_file="${user_home}/.ssh/secrets/${PROFILE}-unlock.key"
        if [[ -s "$key_file" && -r "$key_file" ]]; then
            printf "  ${GREEN}✓${NC} unlock keyfile present (%s)\n" "$key_file"
        elif [[ -e "$key_file" ]]; then
            printf "  ${YELLOW}!${NC} unlock keyfile present but not readable (%s)\n" "$key_file"
        else
            printf "  ${RED}✗${NC} unlock keyfile missing (%s)\n" "$key_file"
            rc=1
        fi
    fi

    # Verify the most recent boot image is newer than the installed config.
    local image="" newest_mtime=0 img img_mtime newest_image=""
    local -a images=()
    while IFS= read -r img; do
        [[ -n "$img" ]] && images+=("$img")
    done < <(list_boot_images || true)

    if [[ "${#images[@]}" -eq 0 ]]; then
        if [[ "$EUID" -ne 0 ]] && ! status_can_sudo && [[ ! -r /boot ]]; then
            printf "  ${YELLOW}!${NC} boot image check skipped: /boot needs root (run: sudo %s status)\n" "$0"
        else
            printf "  ${RED}✗${NC} boot image not found\n"
            rc=1
        fi
    else
        for img in "${images[@]}"; do
            img_mtime="$(path_mtime "$img" || true)"
            if [[ -n "$img_mtime" ]] && (( img_mtime > newest_mtime )); then
                newest_mtime="$img_mtime"
                image="$img"
            fi
        done
        newest_image="$image"

        local newest_config=0 cfg cfg_mtime
        local -a configs=("$HOOKS_CONF" "$MODULES_CONF" "$LIMINE_CONF" "$CMDLINE_CONF" \
            "$HOOK_REMOTE_UNLOCK_RUN" "$HOOK_REMOTE_UNLOCK_INSTALL" "$HOOK_NETCONF_RUN" \
            "${TINYSSH_DIR}/root_key")
        if [[ -d /etc/initcpio/tailscale ]]; then
            configs+=(/etc/initcpio/tailscale/default.env)
        fi
        for cfg in "${configs[@]}"; do
            cfg_mtime="$(path_mtime "$cfg" || true)"
            [[ -n "$cfg_mtime" ]] || continue
            if (( cfg_mtime > newest_config )); then
                newest_config="$cfg_mtime"
            fi
        done

        if [[ -z "$newest_image" || -z "$newest_mtime" || "$newest_mtime" -eq 0 ]]; then
            printf "  ${YELLOW}!${NC} could not read boot image timestamp\n"
            rc=1
        elif (( newest_config > newest_mtime )); then
            printf "  ${RED}✗${NC} boot image is stale (config changed after %s)\n" "$(basename "$newest_image")"
            printf "    Rebuild required: cm patch earlyboot-unlock install ${installed_mode:-hybrid}\n"
            rc=1
        else
            printf "  ${GREEN}✓${NC} boot image newer than config (%s)\n" "$(basename "$newest_image")"
        fi

        # Deep check of the newest image when lsinitcpio is usable.
        if [[ -n "$newest_image" ]]; then
            local image_list=""
            image_list="$(list_image_contents "$newest_image" || true)"
            if [[ -z "$image_list" ]]; then
                printf "  ${YELLOW}!${NC} image content check skipped (needs root; run with sudo for deep check)\n"
            else
                if grep -qx 'hooks/remote-unlock' <<< "$image_list"; then
                    printf "  ${GREEN}✓${NC} image contains remote-unlock hook\n"
                else
                    printf "  ${RED}✗${NC} image is missing remote-unlock hook\n"
                    rc=1
                fi
                if [[ "$installed_mode" == lan || "$installed_mode" == hybrid ]]; then
                    if grep -qx 'hooks/tinyssh' <<< "$image_list" && grep -qE '(^|/)tinysshd$' <<< "$image_list"; then
                        printf "  ${GREEN}✓${NC} image contains TinySSH listener\n"
                    else
                        printf "  ${RED}✗${NC} image is missing TinySSH listener\n"
                        rc=1
                    fi
                fi
                if [[ "$installed_mode" == tailscale || "$installed_mode" == hybrid ]]; then
                    if grep -qx 'hooks/tailscale' <<< "$image_list" && grep -qE '(^|/)tailscaled$' <<< "$image_list"; then
                        printf "  ${GREEN}✓${NC} image contains Tailscale initrd daemon\n"
                    else
                        printf "  ${RED}✗${NC} image is missing Tailscale initrd daemon\n"
                        rc=1
                    fi
                fi
                if grep -q 'remote-unlock-qr' <<< "$image_list"; then
                    printf "  ${YELLOW}!${NC} image still contains old QR assets; rebuild required\n"
                    rc=1
                fi
            fi
        fi
    fi

    printf "  ${CYAN}Note:${NC} the running system booted from the previous image; reboot to activate initramfs/Splash changes.\n"

    if [[ "$rc" -eq 0 ]]; then
        printf "  ${GREEN}Status: INSTALLED${NC} (%s) ${YELLOW}- reboot required to activate${NC}\n" "$installed_mode"
    else
        printf "  ${YELLOW}Status: INCOMPLETE / REBUILD NEEDED${NC} (re-run: cm patch earlyboot-unlock install)\n"
    fi
    return "$rc"
}

install_patch() {
    local requested="${1:-${EARLYBOOT_MODE:-}}"
    local selected_mode=""

    case "$requested" in
        lan|tailscale|hybrid) selected_mode="$requested" ;;
        "") ;;
        *)
            printf "${RED}[✗] Unknown mode: %s${NC}\n" "$requested"
            printf "Use one of: lan, tailscale, hybrid\n"
            exit 1
            ;;
    esac

    detect_profile
    detect_tailscale_initrd_ip
    show_banner

    if [[ -z "$selected_mode" ]]; then
        if [[ "$IS_TTY" == true ]]; then
            local current_mode header
            current_mode="$(current_installed_mode || true)"
            header="Select a remote unlock mode"
            [[ -n "$current_mode" ]] && header+=" (current: ${current_mode})"
            selected_mode="$(choose_tag "$header" \
                "hybrid Hybrid - TinySSH LAN + Tailscale (recommended)" \
                "lan LAN - TinySSH only" \
                "tailscale Tailscale - internet only")" || {
                printf "${YELLOW}Cancelled.${NC}\n"
                return 0
            }
            case "$selected_mode" in
                lan|tailscale|hybrid) ;;
                *)
                    printf "${RED}[✗] Invalid mode: %s${NC}\n" "$selected_mode"
                    return 1
                    ;;
            esac
        else
            selected_mode="hybrid"
            printf "${YELLOW}▷ Non-interactive input; defaulting to hybrid mode (use --yes to apply).${NC}\n"
        fi
    fi

    printf "\n${CYAN}Plan:${NC}\n"
    printf "  Mode:    %s\n" "$selected_mode"
    printf "  Profile: %s (%s, %s)\n" "$PROFILE" "$INTERFACE" "${STATIC_IP:-DHCP}"
    printf "  Port:    %s\n" "$SSH_PORT"
    printf "  Changes: initcpio hooks, Limine netcmdline, TinySSH keys/tailscale initrd, autologin guard, UKI rebuild\n"
    if ! confirm_action "Apply early-boot remote unlock (${selected_mode}) and rebuild the boot image?"; then
        printf "${YELLOW}Cancelled.${NC}\n"
        return 0
    fi

    # Clean up previous names and conflicting legacy network/encryptssh configs if present
    rm -f /etc/mkinitcpio.conf.d/99-earlyboot-unlock.conf \
          /etc/mkinitcpio.conf.d/99-earlyboot-driver.conf \
          /etc/mkinitcpio.conf.d/omarchy_network.conf \
          /etc/limine-entry-tool.d/99-earlyboot-unlock.conf \
          /etc/limine-entry-tool.d/omarchy-network.conf \
          /etc/initcpio/install/encryptssh \
          /etc/initcpio/hooks/encryptssh \
          /etc/initcpio/shells/cryptsetup_shell 2>/dev/null || true

    printf "\n${CYAN}▷ Selected mode: ${WHITE}%s${NC}\n\n" "${selected_mode}"

    install_dependencies "${selected_mode}"
    if [ "$selected_mode" = "lan" ] || [ "$selected_mode" = "hybrid" ]; then
        setup_tinyssh_keys
    fi
    setup_netconf_carrier_wait
    setup_limine_network
    setup_network_driver
    setup_remote_unlock_hook "${selected_mode}"
    setup_mkinitcpio_hooks_dropin "${selected_mode}"
    setup_autologin_guard
    setup_pacman_hook
    rebuild_boot_image

    printf "\n${GREEN}================================================================${NC}\n"
    printf "${GREEN}✓ Configuration completed successfully!${NC}\n"
    printf "${WHITE}To restore the default setup at any time: ${YELLOW}cm patch earlyboot-unlock uninstall${NC}\n"
    printf "${GREEN}================================================================${NC}\n"
}

usage() {
    printf "Usage: %s [--yes] [--port N] [install [lan|tailscale|hybrid]|uninstall|status]\n" "$0"
    printf "  install [mode] : install or update Early-Boot Remote Unlock\n"
    printf "                   modes: lan (TinySSH LAN), tailscale, hybrid (default)\n"
    printf "  uninstall      : clean uninstall and restore Omarchy defaults\n"
    printf "  status         : report installed files, port/key consistency, boot image state\n"
    printf "  --yes, -y      : skip confirmation prompts (required for non-interactive changes)\n"
    printf "  --port N       : TinySSH/unlock port (default 22457, or EARLYBOOT_SSH_PORT)\n"
}

main() {
    local -a positional=()
    while (( $# > 0 )); do
        case "$1" in
            -y|--yes)
                ASSUME_YES=true
                shift
                ;;
            --port)
                if (( $# < 2 )); then
                    printf "${RED}[✗] --port requires a value${NC}\n" >&2
                    exit 1
                fi
                SSH_PORT="$2"
                shift 2
                ;;
            --port=*)
                SSH_PORT="${1#*=}"
                shift
                ;;
            -h|--help|help)
                usage
                return 0
                ;;
            --)
                shift
                positional+=("$@")
                break
                ;;
            -*)
                printf "${RED}[✗] Unknown option: %s${NC}\n" "$1" >&2
                usage >&2
                exit 1
                ;;
            *)
                positional+=("$1")
                shift
                ;;
        esac
    done

    validate_port

    if (( ${#positional[@]} > 2 )); then
        printf "${RED}[✗] Too many arguments${NC}\n" >&2
        usage >&2
        exit 1
    fi

    local cmd="${positional[0]:-}"
    local mode="${positional[1]:-}"

    if [[ -z "$cmd" ]]; then
        if [[ "$IS_TTY" == true ]]; then
            cmd="$(choose_tag "Early-boot remote unlock manager" \
                "status Show installation status and verify boot image" \
                "install Install or update early-boot remote unlock" \
                "uninstall Remove remote unlock and restore Omarchy defaults")" || {
                printf "${YELLOW}Cancelled.${NC}\n"
                return 0
            }
        else
            cmd="install"
        fi
    fi

    case "$cmd" in
        install|apply)
            if [[ -n "$mode" ]]; then
                case "$mode" in
                    lan|tailscale|hybrid) ;;
                    *)
                        printf "${RED}[✗] Unknown mode: %s${NC}\n" "$mode" >&2
                        printf "Use one of: lan, tailscale, hybrid\n" >&2
                        exit 1
                        ;;
                esac
            fi
            local -a elevated=("install")
            [[ -n "$mode" ]] && elevated+=("$mode")
            [[ "$ASSUME_YES" == true ]] && elevated+=("--yes")
            elevated+=("--port" "$SSH_PORT")
            require_root "${elevated[@]}"
            install_patch "$mode"
            ;;
        uninstall|revert|remove)
            local -a elevated=("uninstall")
            [[ "$ASSUME_YES" == true ]] && elevated+=("--yes")
            elevated+=("--port" "$SSH_PORT")
            require_root "${elevated[@]}"
            uninstall
            ;;
        status|check)
            status_patch
            ;;
        *)
            usage >&2
            exit 1
            ;;
    esac
}

main "$@"
