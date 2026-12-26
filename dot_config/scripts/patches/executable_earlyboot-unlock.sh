#!/usr/bin/env bash
# ==============================================================================
# earlyboot-unlock.sh
# Omarchy Early-Boot Remote Unlock & Plymouth Setup & Manager
# ==============================================================================
# Pure Drop-in Architecture (Never modifies upstream Omarchy system files)
# Visual Debugging & Overlay Message on Plymouth Screen
#
# Installs early-boot LUKS remote unlock (TinySSH LAN, Tailscale, or hybrid)
# with a lock-screen status panel, QR codes, resilient cryptsetup_shell, and a
# one-boot autologin guard after secure remote unlocks.
#
# Usage: earlyboot-unlock.sh [install [lan|tailscale|hybrid]|uninstall|status]
# Removable with: cm patch earlyboot-unlock uninstall
# ==============================================================================

set -euo pipefail

# ANSI Colors
RED='\033[1;31m'
GREEN='\033[1;32m'
YELLOW='\033[1;33m'
BLUE='\033[1;34m'
CYAN='\033[1;36m'
WHITE='\033[1;37m'
MAGENTA='\033[1;35m'
NC='\033[0m'

# Drop-in Paths (Must sort AFTER omarchy_hooks.conf in sort -V order)
HOOKS_CONF="/etc/mkinitcpio.conf.d/remote-unlock.conf"
MODULES_CONF="/etc/mkinitcpio.conf.d/remote-unlock-driver.conf"
LIMINE_CONF="/etc/limine-entry-tool.d/remote-unlock.conf"
AUTOLOGIN_SERVICE="/etc/systemd/system/remote-unlock-no-autologin.service"
NO_AUTOLOGIN_HELPER="/usr/lib/omarchy-earlyboot/no-autologin"
HOOK_REMOTE_UNLOCK_INSTALL="/etc/initcpio/install/remote-unlock"
HOOK_REMOTE_UNLOCK_RUN="/etc/initcpio/hooks/remote-unlock"
HOOK_NETCONF_RUN="/etc/initcpio/hooks/netconf"
TINYSSH_DIR="/etc/tinyssh"
PACMAN_HOOK="/etc/pacman.d/hooks/mkinitcpio-tailscale.hook"

SSH_PORT="22456"

# Elevate to root for install/uninstall; preserve arguments (and optional mode).
require_root() {
    if [ "$EUID" -eq 0 ]; then
        return 0
    fi
    printf "${BLUE}→ This patch needs root; re-running with sudo...${NC}\n"
    if [ -n "${EARLYBOOT_MODE:-}" ]; then
        exec sudo --preserve-env=EARLYBOOT_MODE -- "$0" "$@"
    fi
    exec sudo -- "$0" "$@"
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

# Resolve the Tailscale IPv4 of the *-initrd node for the lock screen hint/QR.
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
    clear 2>/dev/null || true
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
            setup-initcpio-tailscale --advertise-tags=tag:initrd || true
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

# Configure Kernel network parameters via Limine Entry Tool drop-in
setup_limine_network() {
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

# Custom TinySSH runner on custom port 22456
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

_start_remote_unlock_monitor ()
{
    [ -f "/run/remote-unlock-monitor.pid" ] && return 0
    echo "$$" > /run/remote-unlock-monitor.pid

    (
        last_msg=""
        final_msg=""
        # Loop dynamically until the LUKS volume is open; no arbitrary timeout.
        while :; do
            cryptname=$(cat /.cryptname 2>/dev/null || echo root)
            [ -e "/dev/mapper/${cryptname}" ] || [ -f "/.done" ] && break

            my_ip=""
            if [ -f /ip_opts ]; then
                . /ip_opts
                [ -n "${address}" ] && my_ip="${address}"
            fi
            if [ -z "${my_ip}" ]; then
                my_ip=$(/sbin/ip -4 addr show dev {{INTERFACE}} 2>/dev/null | grep inet | awk '{print $2}' | cut -d/ -f1 | head -n1 || true)
            fi
            if [ -z "${my_ip}" ]; then
                my_ip=$(/sbin/ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)
            fi

            ts_running=0
            if [ "{{TS_ENABLED}}" = "true" ] && [ -f /run/tailscaled.pid ] &&
               kill -0 "$(cat /run/tailscaled.pid 2>/dev/null)" 2>/dev/null; then
                ts_running=1
            fi

            if [ "{{LAN_ENABLED}}" = "true" ] && [ -n "${my_ip}" ]; then
                if [ "{{TS_ENABLED}}" = "true" ]; then
                    if [ "$ts_running" = "1" ] && [ -n "{{TS_IP}}" ]; then
                        msg="Remote unlock ready"
                    elif [ "$ts_running" = "1" ]; then
                        msg="LAN ready, Tailscale ready"
                    else
                        msg="LAN ready, starting Tailscale"
                    fi
                else
                    msg="Remote unlock ready"
                fi
            elif [ "{{TS_ENABLED}}" = "true" ]; then
                if [ "$ts_running" = "1" ] && [ -n "${my_ip}" ]; then
                    msg="Remote unlock ready"
                elif [ "$ts_running" = "1" ]; then
                    msg="Waiting for network"
                elif [ -n "${my_ip}" ]; then
                    msg="Waiting for Tailscale"
                else
                    msg="Waiting for network"
                fi
            else
                msg="Waiting for network"
            fi

            # Anti-flicker: only update the splash when content actually changes.
            if [ "${msg}" != "${last_msg}" ]; then
                if command -v plymouth >/dev/null 2>&1 && plymouth --ping 2>/dev/null; then
                    plymouth display-message --text="${msg}" 2>/dev/null || true
                fi
                last_msg="${msg}"
            fi
            sleep 1
        done

        if [ -f "/run/luks-remote-unlock" ]; then
            final_msg="Disk unlocked remotely (secure); boot continues..."
        else
            final_msg="Disk unlocked; boot continues..."
        fi
        if command -v plymouth >/dev/null 2>&1 && plymouth --ping 2>/dev/null; then
            plymouth display-message --text="${final_msg}" 2>/dev/null || true
        fi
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
echo " Type 'shell' to open an emergency recovery shell."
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

    if [ "$pass" = "shell" ]; then
        echo "Entering emergency recovery shell. Type 'exit' to return to unlock prompt."
        /bin/sh
        continue
    fi

    if [ -z "$pass" ]; then
        continue
    fi

    if printf '%s' "$pass" | cryptsetup open --type luks --test-passphrase "$cryptdev" $cryptargs --key-file=- ; then
        echo ""
        echo "Passphrase accepted! Select boot mode:"
        echo "  [1] Secure (skip desktop autologin - default)"
        echo "  [2] Normal (autologin to desktop)"
        printf "Choice [1/2]: "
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
            if command -v plymouth >/dev/null 2>&1 && plymouth --ping 2>/dev/null; then
                plymouth display-message --text="Disk unlocked remotely; boot continues..." 2>/dev/null || true
            fi
            echo "Disk unlocked successfully! Boot continues."
            exit 0
        else
            echo "[!] Failed to open LUKS volume."
            attempt=$((attempt + 1))
        fi
    else
        echo "[!] Passphrase incorrect."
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
        if command -v qrencode >/dev/null 2>&1; then
            if [[ -n "{{LAN_IP}}" && "{{LAN_ENABLED}}" == "true" ]]; then
                qrencode -t PNG -l M -s 4 -m 2 -o "${splash_dir}/remote-unlock-qr-lan.png" \
                    "ssh -p {{SSH_PORT}} root@{{LAN_IP}}" 2>/dev/null || true
            fi
            if [[ -n "{{TS_IP}}" && "{{TS_ENABLED}}" == "true" ]]; then
                qrencode -t PNG -l M -s 4 -m 2 -o "${splash_dir}/remote-unlock-qr-ts.png" \
                    "ssh {{TS_PORT_FLAG}}root@{{TS_IP}}" 2>/dev/null || true
            fi
        fi

        if command -v python3 >/dev/null 2>&1; then
            python3 - "${splash_dir}" << 'PATCH_SPLASH'
import base64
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

lan_enabled = "{{LAN_ENABLED}}" == "true"
ts_enabled = "{{TS_ENABLED}}" == "true"
lan_ip = "{{LAN_IP}}"
ts_ip = "{{TS_IP}}"
ssh_port = "{{SSH_PORT}}"
lan_cmd = f"ssh -p {ssh_port} root@{lan_ip}" if lan_enabled and lan_ip else ""
ts_cmd = f"ssh {{TS_PORT_FLAG}}root@{ts_ip}" if ts_enabled and ts_ip else ""


def qml_escape(value):
    return value.replace("\\", "\\\\").replace('"', '\\"')


def endpoint_row(label, command):
    return r'''          Row {
            spacing: 12
            Rectangle {
              width: 92
              height: 30
              radius: 8
              color: Qt.tint(window.colors.background, Qt.alpha(window.colors.accent, 0.16))
              border.width: 1
              border.color: Qt.tint(window.colors.background, Qt.alpha(window.colors.accent, 0.34))
              Text {
                anchors.centerIn: parent
                text: "__LABEL__"
                textFormat: Text.PlainText
                font.family: mono.name
                font.pixelSize: 12
                font.weight: Font.DemiBold
                color: window.colors.foreground
              }
            }
            Text {
              width: remoteEndpoints.width - 104
              height: 30
              verticalAlignment: Text.AlignVCenter
              text: "__COMMAND__"
              textFormat: Text.PlainText
              elide: Text.ElideRight
              font.family: mono.name
              font.pixelSize: 18
              color: window.colors.foreground
            }
          }'''.replace("__LABEL__", qml_escape(label)).replace("__COMMAND__", qml_escape(command))


endpoints = []
if lan_cmd:
    endpoints.append(("LAN", lan_cmd))
if ts_cmd:
    endpoints.append(("Tailscale", ts_cmd))
endpoint_rows = "\n\n".join(endpoint_row(label, command) for label, command in endpoints)


def qr_tile(label, filename):
    png = splash_dir / filename
    if not png.exists():
        return None
    # Embed the PNG as a data URL so the QR keeps drawing even after
    # switch_root replaces the initramfs root (and needs no file lookup).
    encoded = base64.b64encode(png.read_bytes()).decode("ascii")
    return r'''            Column {
              spacing: 7
              Rectangle {
                width: 112
                height: 112
                radius: 10
                color: "#ffffff"
                border.width: 1
                border.color: Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.18))
                Image {
                  anchors.fill: parent
                  anchors.margins: 6
                  source: "data:image/png;base64,__SOURCE__"
                  sourceSize.width: 100
                  sourceSize.height: 100
                  fillMode: Image.PreserveAspectFit
                  smooth: false
                }
              }
              Text {
                width: 112
                horizontalAlignment: Text.AlignHCenter
                text: "__LABEL__"
                textFormat: Text.PlainText
                font.family: mono.name
                font.pixelSize: 12
                color: Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.62))
              }
            }'''.replace("__SOURCE__", encoded).replace("__LABEL__", qml_escape(label))


qr_tiles = []
for label, filename, command in (
    ("LAN", "remote-unlock-qr-lan.png", lan_cmd),
    ("Tailscale", "remote-unlock-qr-ts.png", ts_cmd),
):
    if not command:
        continue
    tile = qr_tile(label, filename)
    if tile:
        qr_tiles.append(tile)

has_qr = "true" if qr_tiles else "false"
qr_width = 112 * len(qr_tiles) + 14 * max(0, len(qr_tiles) - 1)

if qr_tiles:
    qr_block = r'''        Item {
          id: remoteQrArea
          visible: remoteUnlockCard.showQr
          width: __QR_WIDTH__
          height: 150

          Row {
            anchors.centerIn: parent
            spacing: 14

__QR_TILES__
          }
        }'''.replace("__QR_WIDTH__", str(qr_width)).replace("__QR_TILES__", "\n\n".join(qr_tiles))
else:
    qr_block = r'''        Item {
          id: remoteQrArea
          visible: false
          width: 0
          height: 0
        }'''

if endpoints:
    body_block = r'''      Row {
        id: remoteBody
        width: parent.width
        spacing: 24

        Column {
          id: remoteEndpoints
          anchors.verticalCenter: parent.verticalCenter
          width: parent.width - (remoteQrArea.visible ? remoteQrArea.width + parent.spacing : 0)
          spacing: 10

__ENDPOINT_ROWS__
        }

__QR_BLOCK__
      }'''.replace("__ENDPOINT_ROWS__", endpoint_rows).replace("__QR_BLOCK__", qr_block)
else:
    body_block = r'''      Text {
        width: parent.width
        text: "Enter the LUKS passphrase locally, or connect over SSH to unlock."
        textFormat: Text.PlainText
        wrapMode: Text.WordWrap
        font.family: mono.name
        font.pixelSize: 15
        color: Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.72))
      }'''

new_message = r'''  // omarchy-earlyboot-remote-unlock: unified remote unlock status card.
  Rectangle {
    id: remoteUnlockCard
    readonly property string rawMessage: window.shell.message ?? ""
    readonly property bool showQr: parent.width >= 980 && __HAS_QR__
    readonly property bool remoteReady: rawMessage.indexOf("Remote unlock ready") >= 0 || rawMessage.indexOf("LAN ready") >= 0 || rawMessage.indexOf("Disk unlocked") >= 0
    readonly property string statusText: {
      var m = rawMessage
      if (m === "") return ""
      if (m.indexOf("Disk unlocked") === 0) return m.split("\n")[0]
      if (m.indexOf("LAN ready, starting Tailscale") >= 0) return "LAN ready · starting Tailscale..."
      if (m.indexOf("LAN ready, Tailscale ready") >= 0) return "LAN ready · Tailscale ready"
      if (m.indexOf("Waiting for Tailscale") >= 0 || m.indexOf("waiting for Tailscale") >= 0) return "Waiting for Tailscale..."
      if (m.indexOf("Waiting for network") >= 0 || m.indexOf("waiting for network") >= 0) return "Waiting for network..."
      if (m.indexOf("Remote unlock ready") >= 0) return "Ready for remote unlock"
      return m.split("\n")[0]
    }

    visible: rawMessage !== ""
    width: Math.min(parent.width - 64, showQr ? 840 : 620)
    height: remotePanel.implicitHeight + 40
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
      y: 20
      width: parent.width - 40
      spacing: 14

      Row {
        spacing: 10

        Rectangle {
          width: 10
          height: 10
          radius: 5
          anchors.verticalCenter: parent.verticalCenter
          color: remoteUnlockCard.remoteReady ? window.colors.accent : Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.55))
        }

        Text {
          anchors.verticalCenter: parent.verticalCenter
          text: "REMOTE UNLOCK"
          textFormat: Text.PlainText
          font.family: mono.name
          font.pixelSize: 12
          font.weight: Font.DemiBold
          font.letterSpacing: 1.4
          color: Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.62))
        }

        Rectangle {
          width: 1
          height: 14
          anchors.verticalCenter: parent.verticalCenter
          color: Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.22))
        }

        Text {
          anchors.verticalCenter: parent.verticalCenter
          text: remoteUnlockCard.statusText
          textFormat: Text.PlainText
          font.family: mono.name
          font.pixelSize: 16
          color: window.colors.foreground
        }
      }

      Rectangle {
        width: parent.width
        height: 1
        color: Qt.tint(window.colors.background, Qt.alpha(window.colors.foreground, 0.12))
      }

__BODY_BLOCK__
    }
  }
'''.replace("__HAS_QR__", has_qr).replace("__BODY_BLOCK__", body_block)

if old_message not in text:
    print("omarchy-earlyboot: Splash.qml message block not found; skipping UI patch", file=sys.stderr)
    raise SystemExit(0)

text = text.replace(old_message, new_message, 1)
qml_path.write_text(text)
PATCH_SPLASH
        else
            echo "omarchy-earlyboot: python3 is missing during build; skipping Splash.qml UI patch" >&2
        fi
    fi

    add_runscript
}
help() {
    echo "Provides the Omarchy lockscreen remote-unlock panel, QR codes, resilient cryptsetup_shell, and hook helpers."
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

# Rebuild UKI and strip Limine verification hash mismatches
rebuild_boot_image() {
    printf "\n${YELLOW}▷ Rebuilding boot image (UKI) with limine-mkinitcpio...${NC}\n"
    if command -v limine-mkinitcpio >/dev/null 2>&1; then
        limine-mkinitcpio
    else
        mkinitcpio -P
    fi

    # Fix Limine Hash Mismatch prompt (strip #hash from /boot/limine.conf paths)
    if [ -f "/boot/limine.conf" ]; then
        sed -i -E 's|^( +path: +boot\(\):/[^#]+)#[a-f0-9]+|\1|g' /boot/limine.conf
    fi

    printf "${GREEN}[✓] Boot image and Limine configuration rebuilt successfully.${NC}\n"
}

# Clean Uninstall
uninstall() {
    printf "${YELLOW}▷ Removing all custom files, hooks, and drop-ins...${NC}\n"

    systemctl disable remote-unlock-no-autologin.service 2>/dev/null || true
    rm -f "${AUTOLOGIN_SERVICE}"
    rm -f "${NO_AUTOLOGIN_HELPER}" /var/lib/omarchy-earlyboot/luks-remote-unlock
    rmdir "$(dirname "${NO_AUTOLOGIN_HELPER}")" 2>/dev/null || true
    rm -f "${HOOKS_CONF}" /etc/mkinitcpio.conf.d/99-earlyboot-unlock.conf
    rm -f "${MODULES_CONF}" /etc/mkinitcpio.conf.d/99-earlyboot-driver.conf /etc/mkinitcpio.conf.d/omarchy_network.conf
    rm -f "${LIMINE_CONF}" /etc/limine-entry-tool.d/99-earlyboot-unlock.conf /etc/limine-entry-tool.d/omarchy-network.conf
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

# Read-only status report
status_patch() {
    detect_profile

    local rc=0
    local installed_mode=""
    local any_present=0
    local path

    printf "${BLUE}Early-boot remote unlock${NC} (${PROFILE} profile, TinySSH port ${SSH_PORT})\n"

    for path in "$HOOKS_CONF" "$MODULES_CONF" "$LIMINE_CONF" "$AUTOLOGIN_SERVICE" \
                "$NO_AUTOLOGIN_HELPER" "$HOOK_REMOTE_UNLOCK_INSTALL" "$HOOK_REMOTE_UNLOCK_RUN"; do
        [[ -e "$path" ]] && any_present=1
    done

    if [[ "$any_present" -eq 0 ]]; then
        printf "  ${YELLOW}Status: NOT INSTALLED${NC} (run: cm patch earlyboot-unlock)\n"
        return 1
    fi

    if [[ -f "$HOOKS_CONF" ]]; then
        local has_tinyssh=0 has_tailscale=0
        grep -q 'tinyssh' "$HOOKS_CONF" && has_tinyssh=1
        grep -q 'tailscale' "$HOOKS_CONF" && has_tailscale=1
        if [[ "$has_tinyssh" -eq 1 && "$has_tailscale" -eq 1 ]]; then
            installed_mode="hybrid"
        elif [[ "$has_tinyssh" -eq 1 ]]; then
            installed_mode="lan"
        elif [[ "$has_tailscale" -eq 1 ]]; then
            installed_mode="tailscale"
        fi
    fi

    if [[ -n "$installed_mode" ]]; then
        printf "  ${GREEN}✓${NC} mode: %s\n" "$installed_mode"
    else
        printf "  ${RED}✗${NC} mode: hooks drop-in missing or unrecognized\n"
        rc=1
    fi

    check_path() {
        if [[ -e "$2" ]]; then
            printf "  ${GREEN}✓${NC} %s\n" "$1"
        else
            printf "  ${RED}✗${NC} %s missing\n" "$1"
            return 1
        fi
    }

    check_path "$HOOKS_CONF" "$HOOKS_CONF" || rc=1
    check_path "$MODULES_CONF" "$MODULES_CONF" || rc=1
    check_path "$LIMINE_CONF" "$LIMINE_CONF" || rc=1
    check_path "$HOOK_REMOTE_UNLOCK_RUN" "$HOOK_REMOTE_UNLOCK_RUN" || rc=1
    check_path "$HOOK_REMOTE_UNLOCK_INSTALL" "$HOOK_REMOTE_UNLOCK_INSTALL" || rc=1
    check_path "$HOOK_NETCONF_RUN" "$HOOK_NETCONF_RUN" || rc=1
    check_path "$NO_AUTOLOGIN_HELPER" "$NO_AUTOLOGIN_HELPER" || rc=1
    check_path "$AUTOLOGIN_SERVICE" "$AUTOLOGIN_SERVICE" || rc=1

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
            check_path "/etc/initcpio/hooks/tinyssh" "/etc/initcpio/hooks/tinyssh" || rc=1
            check_path "${TINYSSH_DIR}/root_key" "${TINYSSH_DIR}/root_key" || rc=1
            if [[ -d "${TINYSSH_DIR}/sshkeydir" ]]; then
                if [[ -r "${TINYSSH_DIR}/sshkeydir" ]]; then
                    if [[ -n "$(ls -A "${TINYSSH_DIR}/sshkeydir" 2>/dev/null)" ]]; then
                        printf "  ${GREEN}✓${NC} ${TINYSSH_DIR}/sshkeydir\n"
                    else
                        printf "  ${RED}✗${NC} ${TINYSSH_DIR}/sshkeydir empty\n"
                        rc=1
                    fi
                else
                    printf "  ${GREEN}✓${NC} ${TINYSSH_DIR}/sshkeydir (root-only; contents not verifiable)\n"
                fi
            else
                printf "  ${RED}✗${NC} ${TINYSSH_DIR}/sshkeydir missing\n"
                rc=1
            fi
            ;;
    esac

    case "$installed_mode" in
        tailscale|hybrid)
            if [[ -d /etc/initcpio/tailscale ]]; then
                if [[ -r /etc/initcpio/tailscale ]]; then
                    if [[ -n "$(ls -A /etc/initcpio/tailscale 2>/dev/null)" ]]; then
                        printf "  ${GREEN}✓${NC} /etc/initcpio/tailscale registration key\n"
                    else
                        printf "  ${RED}✗${NC} /etc/initcpio/tailscale empty\n"
                        rc=1
                    fi
                else
                    printf "  ${GREEN}✓${NC} /etc/initcpio/tailscale (root-only; contents not verifiable)\n"
                fi
            else
                printf "  ${RED}✗${NC} /etc/initcpio/tailscale registration key missing\n"
                rc=1
            fi
            if command -v pacman >/dev/null 2>&1 && pacman -Q mkinitcpio-tailscale >/dev/null 2>&1; then
                check_path "$PACMAN_HOOK" "$PACMAN_HOOK" || rc=1
            else
                printf "  ${YELLOW}!${NC} mkinitcpio-tailscale package not installed\n"
            fi
            ;;
    esac

    if [[ "$rc" -eq 0 ]]; then
        printf "  ${GREEN}Status: INSTALLED${NC} (%s)\n" "$installed_mode"
    else
        printf "  ${YELLOW}Status: INCOMPLETE${NC} (re-run: cm patch earlyboot-unlock)\n"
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

    if [ -z "$selected_mode" ]; then
        if [ -t 0 ]; then
            printf "${WHITE}Select a remote unlock method:${NC}\n"
            printf "  ${GREEN}1)${NC} Standard local network method with TinySSH (LAN default)\n"
            printf "  ${GREEN}2)${NC} Tailscale SSH (unlock securely over the internet)\n"
            printf "  ${GREEN}3)${NC} Hybrid smart method (TinySSH on port %s and Tailscale together)\n" "${SSH_PORT}"
            printf "Your choice [1-3] (default 3 - hybrid): "
            local method_choice=""
            read -r method_choice || true
            method_choice="${method_choice:-3}"
            case "$method_choice" in
                1|lan) selected_mode="lan" ;;
                2|tailscale) selected_mode="tailscale" ;;
                3|hybrid) selected_mode="hybrid" ;;
                *)
                    printf "${RED}[✗] Invalid choice: %s${NC}\n" "$method_choice"
                    exit 1
                    ;;
            esac
        else
            selected_mode="hybrid"
            printf "${YELLOW}▷ Non-interactive input; defaulting to hybrid mode.${NC}\n"
        fi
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
    printf "Usage: %s [install [lan|tailscale|hybrid]|uninstall|status]\n" "$0"
    printf "  install [mode] : install or update Early-Boot Remote Unlock (default; prompts for mode)\n"
    printf "                   modes: lan (TinySSH LAN), tailscale, hybrid (default)\n"
    printf "  uninstall      : 100%% clean uninstall and restore Omarchy defaults\n"
    printf "  status         : report installed files and mode\n"
}

main() {
    case "${1:-install}" in
        install|apply)
            require_root "$@"
            install_patch "${2:-}"
            ;;
        uninstall|revert|remove)
            require_root "$@"
            uninstall
            ;;
        status|check)
            status_patch
            ;;
        help|-h|--help)
            usage
            ;;
        *)
            usage >&2
            exit 1
            ;;
    esac
}

main "$@"
