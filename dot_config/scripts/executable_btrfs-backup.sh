#!/usr/bin/env bash
# ==============================================================================
# Btrfs Live Backup & 15-Day Incremental Cycle Manager
# ==============================================================================
# Docs: ~/Notes/Tech/Linux/Btrfs Backup System/README.md
# Workspace Source: ~/.local/share/chezmoi/dot_config/scripts/executable_btrfs-backup.sh
# Target: ~/.config/scripts/btrfs-backup.sh
#
# Features:
#   - Automatic drive detection & smart automount checking (UUID based)
#   - 15-day cycle retention (Day 1 Full, Days 2-14 Incremental via 'btrfs send -p')
#   - Full backup of /boot partition and NVRAM EFI boot entries
#   - 24-hour cooldown prevention (with --force bypass)
#   - Safe pruning of previous cycles only after 100% successful new full backup
#   - JSON status reporting for Omarchy Shell widget & live monitoring
# ==============================================================================

set -euo pipefail

# ------------------------------------------------------------------------------
# User & Home Environment Detection
# ------------------------------------------------------------------------------
if [[ -n "${SUDO_USER:-}" ]]; then
    USER_HOME=$(getent passwd "${SUDO_USER}" | cut -d: -f6)
elif [[ $EUID -eq 0 && "${HOME:-}" == "/root" ]]; then
    USER_HOME="$(getent passwd 1000 | cut -d: -f6)"
else
    USER_HOME="${HOME:-$(getent passwd 1000 | cut -d: -f6)}"
fi

# ------------------------------------------------------------------------------
# Load Central Configuration & Secrets (~/.ssh/secrets/btrfs-backup.env)
# ------------------------------------------------------------------------------
HOST_NAME="home"
if [[ -f "${USER_HOME}/.config/name" ]]; then
    HOST_NAME="$(tr -d '[:space:]' < "${USER_HOME}/.config/name")"
elif [[ -f "/etc/hostname" ]]; then
    HOST_NAME="$(tr -d '[:space:]' < "/etc/hostname")"
fi

if [[ -f "${USER_HOME}/.ssh/secrets/btrfs-backup-${HOST_NAME}.env" ]]; then
    ENV_FILE="${USER_HOME}/.ssh/secrets/btrfs-backup-${HOST_NAME}.env"
elif [[ -f "${USER_HOME}/.ssh/secrets/btrfs-backup.env" ]]; then
    ENV_FILE="${USER_HOME}/.ssh/secrets/btrfs-backup.env"
else
    ENV_FILE=""
fi

if [[ -n "${ENV_FILE}" && -f "${ENV_FILE}" ]]; then
    # shellcheck source=/dev/null
    source "${ENV_FILE}"
fi

# Fallback defaults if not set in .env
STANDBY_BACKUP_UUID="${STANDBY_BACKUP_UUID:-${BACKUP_UUID:-}}"
STANDBY_MOUNT_PREFERRED="${STANDBY_MOUNT_PREFERRED:-${BACKUP_MOUNT_PREFERRED:-/mnt/backup}}"
STANDBY_LABEL="${STANDBY_LABEL:-${BACKUP_LABEL:-Standby_Backup}}"
STANDBY_BOOT_UUID="${STANDBY_BOOT_UUID:-${LEXAR_BOOT_UUID:-}}"
STANDBY_BOOT_MOUNT="${STANDBY_BOOT_MOUNT:-${LEXAR_BOOT_MOUNT:-/mnt/standby_boot}}"
STANDBY_LUKS_PARTUUID="${STANDBY_LUKS_PARTUUID:-}"
BACKUP_UUID="${STANDBY_BACKUP_UUID}"
BACKUP_MOUNT_PREFERRED="${STANDBY_MOUNT_PREFERRED}"
BACKUP_LABEL="${STANDBY_LABEL}"
LEXAR_BOOT_UUID="${STANDBY_BOOT_UUID}"
LEXAR_BOOT_MOUNT="${STANDBY_BOOT_MOUNT}"
MAX_CYCLE_DAYS=${MAX_CYCLE_DAYS:-15}
COOLDOWN_SECONDS=${COOLDOWN_SECONDS:-86400}  # 24 hours
ROOT_MOUNT="${ROOT_MOUNT:-/}"
HOME_MOUNT="${HOME_MOUNT:-/home}"
LOCAL_SNAP_DIR="${LOCAL_SNAP_DIR:-/.snapshots}"
LOG_FILE="${LOG_FILE:-/var/log/btrfs-backup.log}"
SSOT_STATE_FILE="${SSOT_STATE_FILE:-${USER_HOME}/Notes/SSoT/BtrfsBackup/hosts/${HOST_NAME}/state.json}"

STATUS_STATE_DIR="${USER_HOME}/.local/state/btrfs-backup"
STATUS_JSON="${STATUS_STATE_DIR}/status.json"

# Helper to find current active backup mount or preferred path
get_active_backup_mount() {
    local dev_part
    dev_part=$(blkid -U "${BACKUP_UUID}" 2>/dev/null || true)
    local active=""
    if [[ -n "${dev_part}" ]]; then
        active=$(findmnt -rn -t btrfs -S "${dev_part}" -o TARGET 2>/dev/null | head -n 1 || true)
    fi
    if [[ -n "${active}" && -d "${active}" ]]; then
        echo "${active}"
    else
        echo "${BACKUP_MOUNT_PREFERRED}"
    fi
}

# Flags
FORCE_RUN=false
DRY_RUN=false
STATUS_ONLY=false
PROBE_ONLY=false

# ------------------------------------------------------------------------------
# Logging & Output Helpers
# ------------------------------------------------------------------------------
log() {
    local level="$1"
    shift
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] [${level}] $*"
    echo "${msg}"
    if [[ -w "$(dirname "${LOG_FILE}")" ]] || [[ $EUID -eq 0 ]]; then
        echo "${msg}" >> "${LOG_FILE}" 2>/dev/null || true
    fi
}

log_info()  { log "INFO" "$@"; }
log_warn()  { log "WARN" "$@"; }
log_error() { log "ERROR" "$@"; }

# ------------------------------------------------------------------------------
# Desktop Notification Helper (Wayland / Systemd / Multi-user safe)
# ------------------------------------------------------------------------------
notify_desktop() {
    local title="$1"
    local message="$2"
    local urgency="${3:-normal}" # low, normal, critical
    local icon="${4:-drive-harddisk}"

    local target_user="${SUDO_USER:-unreal}"
    if [[ -z "${target_user}" || "${target_user}" == "root" ]]; then
        target_user=$(who | awk '$2 ~ /tty|pts/ {print $1}' | head -n 1)
        [[ -z "${target_user}" ]] && target_user="unreal"
    fi
    local target_uid
    target_uid=$(id -u "${target_user}" 2>/dev/null || echo 1000)
    local bus_addr="unix:path=/run/user/${target_uid}/bus"

    if command -v notify-send >/dev/null 2>&1; then
        if [[ $EUID -eq 0 && -n "${target_user}" && "${target_user}" != "root" ]]; then
            sudo -u "${target_user}" \
                DBUS_SESSION_BUS_ADDRESS="${bus_addr}" \
                XDG_RUNTIME_DIR="/run/user/${target_uid}" \
                notify-send -a "Btrfs Backup" -u "${urgency}" -i "${icon}" "${title}" "${message}" 2>/dev/null || true
        else
            notify-send -a "Btrfs Backup" -u "${urgency}" -i "${icon}" "${title}" "${message}" 2>/dev/null || true
        fi
    fi
}

# ------------------------------------------------------------------------------
# JSON Status Helper
# ------------------------------------------------------------------------------
update_status_json() {
    local status="${1:-idle}"
    local message="${2:-}"
    local backup_type="${3:-unknown}"
    local cycle_day="${4:-0}"
    local cycle_id="${5:-unknown}"

    local disk_mounted="false"
    local storage_used=0
    local storage_avail=0
    local storage_used_h="0B"
    local storage_avail_h="0B"
    local total_snaps=0

    # Detect if drive partition is connected
    local dev_part
    dev_part=$(blkid -U "${BACKUP_UUID}" 2>/dev/null || true)
    local is_connected="false"
    [[ -n "${dev_part}" ]] && is_connected="true"

    # Find active mountpoint if any
    local active_mount=""
    if [[ -n "${dev_part}" ]]; then
        active_mount=$(findmnt -rn -t btrfs -S "${dev_part}" -o TARGET 2>/dev/null | head -n 1 || true)
    fi

    if [[ -n "${active_mount}" && -d "${active_mount}" ]]; then
        disk_mounted="true"
        # Read storage usage in bytes
        if command -v df >/dev/null 2>&1; then
            storage_used=$(df -B1 "${active_mount}" 2>/dev/null | awk 'NR==2 {print $3}' || echo 0)
            storage_avail=$(df -B1 "${active_mount}" 2>/dev/null | awk 'NR==2 {print $4}' || echo 0)
            storage_used_h=$(df -h "${active_mount}" 2>/dev/null | awk 'NR==2 {print $3}' || echo "0B")
            storage_avail_h=$(df -h "${active_mount}" 2>/dev/null | awk 'NR==2 {print $4}' || echo "0B")
        fi
        if [[ -d "${active_mount}/snapshots" ]] && [[ -r "${active_mount}/snapshots" ]]; then
            total_snaps=$(find "${active_mount}/snapshots" -maxdepth 1 -mindepth 1 -type d 2>/dev/null | wc -l || echo 0)
        fi
        if [[ ${total_snaps} -eq 0 ]] && [[ -f "${active_mount}/status.json" ]] && command -v jq >/dev/null 2>&1; then
            total_snaps=$(jq -r '.total_snapshots // 0' "${active_mount}/status.json" 2>/dev/null || echo 0)
        fi
    elif [[ -f "${STATUS_JSON}" ]] && command -v jq >/dev/null 2>&1; then
        # Preserve cached values when unmounted
        storage_used=$(jq -r '.storage_used_bytes // 0' "${STATUS_JSON}" 2>/dev/null || echo 0)
        storage_avail=$(jq -r '.storage_avail_bytes // 0' "${STATUS_JSON}" 2>/dev/null || echo 0)
        storage_used_h=$(jq -r '.storage_used_human // "0B"' "${STATUS_JSON}" 2>/dev/null || echo "0B")
        storage_avail_h=$(jq -r '.storage_avail_human // "0B"' "${STATUS_JSON}" 2>/dev/null || echo "0B")
        total_snaps=$(jq -r '.total_snapshots // 0' "${STATUS_JSON}" 2>/dev/null || echo 0)
        if [[ "${cycle_day}" -eq 0 ]]; then
            cycle_day=$(jq -r '.cycle_day // 0' "${STATUS_JSON}" 2>/dev/null || echo 0)
        fi
        if [[ "${cycle_id}" == "unknown" || "${cycle_id}" == "none" ]]; then
            cycle_id=$(jq -r '.cycle_id // "none"' "${STATUS_JSON}" 2>/dev/null || echo "none")
        fi
        if [[ "${backup_type}" == "unknown" || "${backup_type}" == "none" ]]; then
            backup_type=$(jq -r '.last_backup_type // "none"' "${STATUS_JSON}" 2>/dev/null || echo "none")
        fi
    fi

    local last_ts="null"
    if [[ -n "${active_mount}" ]]; then
        if [[ -f "${active_mount}/backup_state.json" ]] && command -v jq >/dev/null 2>&1; then
            last_ts=$(jq -r '.last_success_timestamp // empty' "${active_mount}/backup_state.json" 2>/dev/null || echo "null")
        elif [[ -f "${active_mount}/status.json" ]] && command -v jq >/dev/null 2>&1; then
            last_ts=$(jq -r '.last_success_timestamp // empty' "${active_mount}/status.json" 2>/dev/null || echo "null")
        fi
    elif [[ -f "${STATUS_JSON}" ]] && command -v jq >/dev/null 2>&1; then
        last_ts=$(jq -r '.last_success_timestamp // empty' "${STATUS_JSON}" 2>/dev/null || echo "null")
    fi

    # Detect current systemd timer schedule dynamically
    local timer_sched="Unknown"
    local timer_is_active="false"
    local next_backup_ts="null"
    if command -v systemctl >/dev/null 2>&1; then
        local raw_cal
        raw_cal=$(systemctl cat btrfs-backup.timer 2>/dev/null | grep -E "^\s*OnCalendar\s*=" | tail -n 1 | cut -d= -f2- | xargs || true)
        if [[ -n "${raw_cal}" ]]; then
            timer_sched="${raw_cal}"
        fi
        if systemctl is-active --quiet btrfs-backup.timer 2>/dev/null; then
            timer_is_active="true"
            local next_str
            next_str=$(systemctl show btrfs-backup.timer -p NextElapseUSecRealtime --value 2>/dev/null || echo "")
            if [[ -n "${next_str}" && "${next_str}" != "n/a" ]]; then
                next_backup_ts=$(date -d "${next_str}" +%s 2>/dev/null || echo "null")
            fi
        fi
    fi

    # Fallback next backup estimation based on cooldown and last success if timer is inactive or not elapsed
    if [[ "${next_backup_ts}" == "null" ]] && [[ "${last_ts}" != "null" && "${last_ts}" -gt 0 ]]; then
        next_backup_ts=$(( last_ts + COOLDOWN_SECONDS ))
    fi

    local json_payload
    json_payload=$(cat <<EOF
{
  "status": "${status}",
  "message": "${message}",
  "last_backup_type": "${backup_type}",
  "cycle_day": ${cycle_day:-0},
  "cycle_id": "${cycle_id:-unknown}",
  "total_snapshots": ${total_snaps:-0},
  "backup_disk_uuid": "${BACKUP_UUID}",
  "backup_disk_connected": ${is_connected},
  "backup_disk_mounted": ${disk_mounted},
  "mount_point": "${active_mount}",
  "storage_used_bytes": ${storage_used:-0},
  "storage_avail_bytes": ${storage_avail:-0},
  "storage_used_human": "${storage_used_h:-0B}",
  "storage_avail_human": "${storage_avail_h:-0B}",
  "last_success_timestamp": ${last_ts:-null},
  "next_backup_timestamp": ${next_backup_ts:-null},
  "timer_schedule": "${timer_sched}",
  "timer_active": ${timer_is_active},
  "updated_at": "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
}
EOF
)

    # Persist atomically to ~/.local/state/btrfs-backup/status.json
    mkdir -p "${STATUS_STATE_DIR}" 2>/dev/null || true
    echo "${json_payload}" > "${STATUS_JSON}.tmp" 2>/dev/null && mv -f "${STATUS_JSON}.tmp" "${STATUS_JSON}" 2>/dev/null || true
    chmod 644 "${STATUS_JSON}" 2>/dev/null || true
    if [[ $EUID -eq 0 && -n "${SUDO_USER:-}" ]]; then
        chown -R "${SUDO_USER}:" "${STATUS_STATE_DIR}" 2>/dev/null || true
    fi
    
    # If backup partition is mounted and writable, keep a copy there too
    if [[ -n "${active_mount}" && -d "${active_mount}" && -w "${active_mount}" ]]; then
        echo "${json_payload}" > "${active_mount}/status.json.tmp" 2>/dev/null && mv -f "${active_mount}/status.json.tmp" "${active_mount}/status.json" 2>/dev/null || true
    fi

    echo "${json_payload}"
}

# ------------------------------------------------------------------------------
# Check Privileges
# ------------------------------------------------------------------------------
require_root() {
    if [[ $EUID -ne 0 ]]; then
        log_error "This script must be run as root (or via sudo)."
        exit 1
    fi
}

# ------------------------------------------------------------------------------
# Mount Verification & Preparation
# ------------------------------------------------------------------------------
ACTIVE_BACKUP_MOUNT=""
SNAPSHOT_DIR=""
BOOT_BACKUP_DIR=""
STATE_FILE=""

setup_target_paths() {
    local target_mount="$1"
    ACTIVE_BACKUP_MOUNT="${target_mount}"
    SNAPSHOT_DIR="${ACTIVE_BACKUP_MOUNT}/snapshots"
    BOOT_BACKUP_DIR="${ACTIVE_BACKUP_MOUNT}/boot_backups"
    STATE_FILE="${ACTIVE_BACKUP_MOUNT}/backup_state.json"
}

ensure_backup_mounted() {
    local dev_part
    dev_part=$(blkid -U "${BACKUP_UUID}" 2>/dev/null || true)
    if [[ -z "${dev_part}" ]]; then
        log_warn "Target backup drive with UUID ${BACKUP_UUID} is absent/disconnected."
        notify_desktop "Btrfs Backup Cancelled" "External backup SSD is absent or disconnected. Backup skipped." "normal" "drive-harddisk"
        update_status_json "disconnected" "Backup cancelled: External backup SSD absent/disconnected." "none" 0 "none"
        exit 0
    fi

    local current_mount
    current_mount=$(findmnt -rn -t btrfs -S "${dev_part}" -o TARGET 2>/dev/null | head -n 1 || true)

    if [[ -n "${current_mount}" && -d "${current_mount}" ]]; then
        log_info "Backup drive is already mounted at: ${current_mount}"
        setup_target_paths "${current_mount}"
    else
        log_info "Mounting backup partition (${dev_part}) to ${BACKUP_MOUNT_PREFERRED}..."
        mkdir -p "${BACKUP_MOUNT_PREFERRED}"
        mount -t btrfs -o compress=zstd:3 "${dev_part}" "${BACKUP_MOUNT_PREFERRED}" || {
            log_error "Failed to mount ${BACKUP_MOUNT_PREFERRED} on ${dev_part}."
            notify_desktop "Btrfs Backup Failed" "Failed to mount backup partition on external SSD." "critical" "dialog-error"
            update_status_json "error" "Failed to mount backup partition." "unknown" 0 "unknown"
            exit 2
        }
        setup_target_paths "${BACKUP_MOUNT_PREFERRED}"
    fi

    # Ensure required destination directories exist
    mkdir -p "${SNAPSHOT_DIR}" "${BOOT_BACKUP_DIR}" "${LOCAL_SNAP_DIR}"
    chmod 755 "${SNAPSHOT_DIR}" "${BOOT_BACKUP_DIR}" 2>/dev/null || true
    chmod 700 "${LOCAL_SNAP_DIR}" 2>/dev/null || true
}

# Safely unmount backup repository partition
unmount_backup_repo() {
    local target="${ACTIVE_BACKUP_MOUNT:-$(get_active_backup_mount)}"
    if [[ -n "${target}" ]] && findmnt -rn "${target}" >/dev/null 2>&1; then
        sync
        log_info "Unmounting ${target}..."
        umount "${target}" 2>/dev/null || umount -l "${target}" 2>/dev/null || true
    fi
}

# Probe drive metadata manually on demand (drive stays mounted)
probe_and_update_state() {
    require_root
    log_info "Probing backup drive state on demand..."

    local dev_part
    dev_part=$(blkid -U "${BACKUP_UUID}" 2>/dev/null || true)
    if [[ -z "${dev_part}" ]]; then
        log_warn "Backup partition (${BACKUP_UUID}) is not currently connected."
        update_status_json "disconnected" "External backup drive disconnected." "none" 0 "none"
        echo "Drive not connected."
        return 0
    fi

    # Ensure mounted to refresh metadata
    ensure_backup_mounted
    read_state
    local current_status="idle"
    local current_msg="Drive connected and ready."
    local backup_type="incremental"

    if [[ -f "${ACTIVE_BACKUP_MOUNT}/backup_state.json" ]] && command -v jq >/dev/null 2>&1; then
        if [[ "${CYCLE_COUNT}" -eq 1 ]]; then
            backup_type="full"
        else
            backup_type="incremental"
        fi
    elif [[ -f "${ACTIVE_BACKUP_MOUNT}/status.json" ]] && command -v jq >/dev/null 2>&1; then
        current_status=$(jq -r '.status // "idle"' "${ACTIVE_BACKUP_MOUNT}/status.json" 2>/dev/null || echo "idle")
        backup_type=$(jq -r '.last_backup_type // "incremental"' "${ACTIVE_BACKUP_MOUNT}/status.json" 2>/dev/null || echo "incremental")
        current_msg=$(jq -r '.message // "Drive connected."' "${ACTIVE_BACKUP_MOUNT}/status.json" 2>/dev/null || echo "Drive connected.")
    fi

    # Record state into persistent local state file
    update_status_json "${current_status}" "${current_msg}" "${backup_type}" "${CYCLE_COUNT:-0}" "${CURRENT_CYCLE_ID:-none}"
    
    echo "✓ Backup drive metadata refreshed successfully."
}

# ------------------------------------------------------------------------------
# State File Management
# ------------------------------------------------------------------------------
read_state() {
    local dev_part
    dev_part=$(blkid -U "${BACKUP_UUID}" 2>/dev/null || true)
    local active_mount=""
    if [[ -n "${dev_part}" ]]; then
        active_mount=$(findmnt -rn -t btrfs -S "${dev_part}" -o TARGET 2>/dev/null | head -n 1 || true)
    fi

    if [[ -n "${active_mount}" && -d "${active_mount}" ]]; then
        if [[ -f "${active_mount}/backup_state.json" ]] && command -v jq >/dev/null 2>&1; then
            CURRENT_CYCLE_ID=$(jq -r '.current_cycle_id // empty' "${active_mount}/backup_state.json" 2>/dev/null || echo "")
            CYCLE_COUNT=$(jq -r '.cycle_count // 0' "${active_mount}/backup_state.json" 2>/dev/null || echo "0")
            LAST_SUCCESS_TS=$(jq -r '.last_success_timestamp // 0' "${active_mount}/backup_state.json" 2>/dev/null || echo "0")
            PARENT_ROOT_SNAP=$(jq -r '.parent_root_snap // empty' "${active_mount}/backup_state.json" 2>/dev/null || echo "")
            PARENT_HOME_SNAP=$(jq -r '.parent_home_snap // empty' "${active_mount}/backup_state.json" 2>/dev/null || echo "")
        elif [[ -f "${active_mount}/status.json" ]] && command -v jq >/dev/null 2>&1; then
            CURRENT_CYCLE_ID=$(jq -r '.cycle_id // empty' "${active_mount}/status.json" 2>/dev/null || echo "")
            CYCLE_COUNT=$(jq -r '.cycle_day // 0' "${active_mount}/status.json" 2>/dev/null || echo "0")
            LAST_SUCCESS_TS=$(jq -r '.last_success_timestamp // 0' "${active_mount}/status.json" 2>/dev/null || echo "0")
            PARENT_ROOT_SNAP=""
            PARENT_HOME_SNAP=""
        else
            CURRENT_CYCLE_ID=""
            CYCLE_COUNT=0
            LAST_SUCCESS_TS=0
            PARENT_ROOT_SNAP=""
            PARENT_HOME_SNAP=""
        fi
    elif [[ -f "${STATUS_JSON}" ]] && command -v jq >/dev/null 2>&1; then
        CURRENT_CYCLE_ID=$(jq -r '.cycle_id // empty' "${STATUS_JSON}" 2>/dev/null || echo "")
        CYCLE_COUNT=$(jq -r '.cycle_day // 0' "${STATUS_JSON}" 2>/dev/null || echo "0")
        LAST_SUCCESS_TS=$(jq -r '.last_success_timestamp // 0' "${STATUS_JSON}" 2>/dev/null || echo "0")
        PARENT_ROOT_SNAP=""
        PARENT_HOME_SNAP=""
    else
        CURRENT_CYCLE_ID=""
        CYCLE_COUNT=0
        LAST_SUCCESS_TS=0
        PARENT_ROOT_SNAP=""
        PARENT_HOME_SNAP=""
    fi
}

save_state() {
    local cycle_id="$1"
    local cycle_count="$2"
    local parent_root="$3"
    local parent_home="$4"
    local last_ts
    last_ts=$(date +%s)

    local json_state
    json_state=$(cat <<EOF
{
  "current_cycle_id": "${cycle_id}",
  "cycle_count": ${cycle_count},
  "last_success_timestamp": ${last_ts},
  "parent_root_snap": "${parent_root}",
  "parent_home_snap": "${parent_home}",
  "updated_at": "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
}
EOF
)
    echo "${json_state}" > "${STATE_FILE}.tmp"
    mv -f "${STATE_FILE}.tmp" "${STATE_FILE}"
}

# ------------------------------------------------------------------------------
# Standby Bootable OS Refresh & SSoT State Management
# ------------------------------------------------------------------------------
update_standby_bootable_system() {
    local root_snap="$1"
    local home_snap="$2"
    local bootable_dir="${ACTIVE_BACKUP_MOUNT}/@bootable_system"
    local bootable_root="${bootable_dir}/@"
    local bootable_home="${bootable_dir}/@home"

    log_info "Updating standby bootable clone on Lexar SSD (@bootable_system)..."

    if [[ ! -d "${bootable_dir}" ]]; then
        btrfs subvolume create "${bootable_dir}" || mkdir -p "${bootable_dir}"
    fi

    # 1. Refresh @ (Root)
    if [[ -d "${bootable_root}" ]]; then
        log_info "Removing outdated standby root subvolume..."
        btrfs subvolume delete --recursive "${bootable_root}" 2>/dev/null || btrfs subvolume delete "${bootable_root}" 2>/dev/null || rm -rf "${bootable_root}"
    fi
    log_info "Creating fresh RW clone of root (${root_snap} -> @)..."
    btrfs subvolume snapshot "${SNAPSHOT_DIR}/${root_snap}" "${bootable_root}"

    # 2. Adjust fstab and crypttab in the standby clone to point to Standby LUKS/Btrfs
    if [[ -f "${bootable_root}/etc/fstab" ]]; then
        log_info "Writing clean /etc/fstab in standby bootable root..."
        cat <<EOF > "${bootable_root}/etc/fstab"
# Static information about the filesystems (Omarchy Standby on ${HOST_NAME}).
# <file system> <dir> <type> <options> <dump> <pass>
UUID=${STANDBY_BACKUP_UUID}	/	btrfs	rw,relatime,compress=zstd:3,ssd,space_cache=v2,subvol=/@bootable_system/@	0 0
UUID=${STANDBY_BACKUP_UUID}	/home	btrfs	rw,relatime,compress=zstd:3,ssd,space_cache=v2,subvol=/@bootable_system/@home	0 0
UUID=${STANDBY_BACKUP_UUID}	/var/cache/pacman/pkg	btrfs	rw,relatime,compress=zstd:3,ssd,space_cache=v2,subvol=/@bootable_system/@pkg	0 0
UUID=${STANDBY_BACKUP_UUID}	/var/log	btrfs	rw,relatime,compress=zstd:3,ssd,space_cache=v2,subvol=/@bootable_system/@log	0 0
UUID=${STANDBY_BOOT_UUID}	/boot	vfat	rw,relatime,fmask=0077,dmask=0077,codepage=437,iocharset=ascii,shortname=mixed,utf8,errors=remount-ro	0 2
EOF
    fi

    # Ensure clean /etc/crypttab inside standby clone (early boot already unlocks container as 'root')
    if [[ -d "${bootable_root}/etc" ]]; then
        cat <<EOF > "${bootable_root}/etc/crypttab"
# Configuration for encrypted block devices on Standby System.
# Standby LUKS2 container is opened by initramfs during early boot as 'root'.
EOF
    fi

    # Ensure auxiliary subvolumes exist
    if [[ ! -d "${bootable_dir}/@log" ]]; then
        btrfs subvolume create "${bootable_dir}/@log" 2>/dev/null || true
    fi
    if [[ ! -d "${bootable_dir}/@pkg" ]]; then
        btrfs subvolume create "${bootable_dir}/@pkg" 2>/dev/null || true
    fi

    # 3. Refresh @home
    if [[ -d "${bootable_home}" ]]; then
        log_info "Removing outdated standby home subvolume..."
        btrfs subvolume delete --recursive "${bootable_home}" 2>/dev/null || btrfs subvolume delete "${bootable_home}" 2>/dev/null || rm -rf "${bootable_home}"
    fi
    log_info "Creating fresh RW clone of home (${home_snap} -> @home)..."
    btrfs subvolume snapshot "${SNAPSHOT_DIR}/${home_snap}" "${bootable_home}"

    # 4. Sync /boot contents to Standby EFI partition
    local standby_boot_dev
    standby_boot_dev=$(blkid -U "${STANDBY_BOOT_UUID}" 2>/dev/null || true)
    if [[ -n "${standby_boot_dev}" ]]; then
        mkdir -p "${STANDBY_BOOT_MOUNT}"
        if ! findmnt -rn "${STANDBY_BOOT_MOUNT}" >/dev/null 2>&1; then
            mount "${standby_boot_dev}" "${STANDBY_BOOT_MOUNT}" 2>/dev/null || true
        fi
        if findmnt -rn "${STANDBY_BOOT_MOUNT}" >/dev/null 2>&1; then
            log_info "Syncing kernels and bootloader to Standby EFI partition..."
            rsync -aAX --delete /boot/ "${STANDBY_BOOT_MOUNT}/"

            # Determine Standby LUKS PARTUUID dynamically if not explicitly specified
            local luks_partuuid="${STANDBY_LUKS_PARTUUID:-}"
            if [[ -z "${luks_partuuid}" ]]; then
                # Find the underlying physical partition for the backup mapper device
                local backup_dev backup_slave
                backup_dev=$(blkid -U "${STANDBY_BACKUP_UUID}" 2>/dev/null || true)
                if [[ -n "${backup_dev}" ]]; then
                    backup_slave=$(lsblk -no PKNAME "${backup_dev}" 2>/dev/null | head -n 1 || true)
                    if [[ -n "${backup_slave}" ]]; then
                        luks_partuuid=$(blkid -s PARTUUID -o value "/dev/${backup_slave}" 2>/dev/null || true)
                    fi
                fi
            fi

            # Ensure limine.conf preserves its specific cmdline with Standby PARTUUID and rootflags
            if [[ -n "${luks_partuuid}" ]]; then
                sed -i "s/cryptdevice=PARTUUID=[a-f0-9-]\{36\}:root/cryptdevice=PARTUUID=${luks_partuuid}:root/g" "${STANDBY_BOOT_MOUNT}/limine.conf" 2>/dev/null || true
            fi
            sed -i "s/subvol=@/subvol=@bootable_system\/@/g" "${STANDBY_BOOT_MOUNT}/limine.conf" 2>/dev/null || true
            sed -i "s/resume=[^ ]* //g" "${STANDBY_BOOT_MOUNT}/limine.conf" 2>/dev/null || true
            sed -i "s/resume_offset=[^ ]* //g" "${STANDBY_BOOT_MOUNT}/limine.conf" 2>/dev/null || true
            sed -i "s/interface_branding: Omarchy Bootloader/interface_branding: Omarchy Standby Bootloader (${HOST_NAME})/g" "${STANDBY_BOOT_MOUNT}/limine.conf" 2>/dev/null || true
            sed -i "s/interface_branding: Omarchy Standby Bootloader (Lexar)/interface_branding: Omarchy Standby Bootloader (${HOST_NAME})/g" "${STANDBY_BOOT_MOUNT}/limine.conf" 2>/dev/null || true
        fi
    fi

    # 5. Inject SSoT metadata into state.json
    if [[ -n "${SSOT_STATE_FILE}" && -f "${SSOT_STATE_FILE}" ]] && command -v jq >/dev/null 2>&1; then
        log_info "Updating SSoT metadata at ${SSOT_STATE_FILE}..."
        local tmp_ssot="${SSOT_STATE_FILE}.tmp"
        jq \
          --arg ts "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
          --arg root_snap "${root_snap}" \
          --arg home_snap "${home_snap}" \
          --arg boot_archive "boot_$(date '+%Y%m%d').tar.zst" \
          '.last_updated = $ts | .status = "healthy" | .standby_backup.status = "ready_and_bootable" | .latest_backups.root_snapshot = $root_snap | .latest_backups.home_snapshot = $home_snap | .latest_backups.boot_archive = $boot_archive | .latest_backups.last_sync_timestamp = $ts' \
          "${SSOT_STATE_FILE}" > "${tmp_ssot}" 2>/dev/null && mv -f "${tmp_ssot}" "${SSOT_STATE_FILE}" 2>/dev/null || true
    fi
}

# ------------------------------------------------------------------------------
# Pruning Old Backup Cycles
# ------------------------------------------------------------------------------
prune_old_cycles() {
    local active_cycle_id="$1"
    log_info "Evaluating previous snapshot cycles for safe pruning (Active Cycle: ${active_cycle_id})..."

    if [[ -d "${SNAPSHOT_DIR}" ]]; then
        for snap in "${SNAPSHOT_DIR}"/*; do
            [[ -e "${snap}" ]] || continue
            local snap_name
            snap_name=$(basename "${snap}")
            # If snapshot belongs to an older cycle, delete safely
            if [[ "${snap_name}" =~ ^(root|home)_([0-9]{8})_([0-9]{6})$ ]]; then
                local snap_cycle="cycle_${BASH_REMATCH[2]}"
                # Only delete if it does NOT match current active cycle prefix
                if [[ "${snap_cycle}" != "${active_cycle_id}" ]]; then
                    log_info "Pruning old snapshot: ${snap}"
                    if [[ "${DRY_RUN}" == "false" ]]; then
                        btrfs subvolume delete --recursive "${snap}" 2>/dev/null || btrfs subvolume delete "${snap}" 2>/dev/null || rm -rf "${snap}"
                    else
                        echo "[DRY-RUN] Would prune old snapshot: ${snap}"
                    fi
                fi
            fi
        done
    fi

    # Prune old boot archives and metadata
    if [[ -d "${BOOT_BACKUP_DIR}" ]]; then
        for boot_file in "${BOOT_BACKUP_DIR}"/*; do
            [[ -e "${boot_file}" ]] || continue
            local base
            base=$(basename "${boot_file}")
            if [[ "${base}" =~ ^(boot|efibootmgr|blkid|lsblk|sfdisk|fstab)_([0-9]{8}) ]]; then
                local file_cycle="cycle_${BASH_REMATCH[2]}"
                if [[ "${file_cycle}" != "${active_cycle_id}" ]]; then
                    log_info "Pruning old boot/metadata file: ${boot_file}"
                    if [[ "${DRY_RUN}" == "false" ]]; then
                        rm -f "${boot_file}"
                    else
                        echo "[DRY-RUN] Would delete old boot file: ${boot_file}"
                    fi
                fi
            fi
        done
    fi
}

# ------------------------------------------------------------------------------
# Cleanup Handler on Exit/Interrupt
# ------------------------------------------------------------------------------
cleanup() {
    local exit_code=$?
    if [[ ${exit_code} -ne 0 ]] && [[ "${STATUS_ONLY}" == "false" ]]; then
        log_error "Backup process aborted with exit code ${exit_code}."
        update_status_json "error" "Backup failed or interrupted (Exit code: ${exit_code})." "failed" 0 "none"
    fi
}
trap cleanup INT TERM

# ------------------------------------------------------------------------------
# Main Backup Execution Routine
# ------------------------------------------------------------------------------
run_backup() {
    require_root
    log_info "================================================================"
    log_info "Starting Btrfs Live Backup Routine..."
    log_info "================================================================"

    ensure_backup_mounted
    read_state

    local now_ts
    now_ts=$(date +%s)
    local time_diff=$(( now_ts - LAST_SUCCESS_TS ))

    # 1. Cooldown Check
    if [[ "${FORCE_RUN}" == "false" ]] && [[ ${LAST_SUCCESS_TS} -gt 0 ]] && [[ ${time_diff} -lt ${COOLDOWN_SECONDS} ]]; then
        local hours_left=$(( (COOLDOWN_SECONDS - time_diff) / 3600 ))
        local mins_left=$(( ((COOLDOWN_SECONDS - time_diff) % 3600) / 60 ))
        log_info "Cooldown active. Last backup was completed $(( time_diff / 3600 ))h $(( (time_diff % 3600) / 60 ))m ago."
        log_info "Next scheduled backup in ${hours_left}h ${mins_left}m. Use --force to bypass."
        update_status_json "idle" "Cooldown active (${hours_left}h ${mins_left}m remaining)." "none" "${CYCLE_COUNT}" "${CURRENT_CYCLE_ID}"
        exit 0
    fi

    update_status_json "running" "Creating snapshots and transferring data..." "evaluating" "${CYCLE_COUNT}" "${CURRENT_CYCLE_ID}"

    local date_tag
    date_tag=$(date '+%Y%m%d_%H%M%S')
    local date_day
    date_day=$(date '+%Y%m%d')

    local new_root_snap="root_${date_tag}"
    local new_home_snap="home_${date_tag}"
    local local_root_snap="${LOCAL_SNAP_DIR}/${new_root_snap}"
    local local_home_snap="${LOCAL_SNAP_DIR}/${new_home_snap}"
    local dest_root_snap="${SNAPSHOT_DIR}/${new_root_snap}"
    local dest_home_snap="${SNAPSHOT_DIR}/${new_home_snap}"

    local is_full_backup=false
    local next_cycle_count=$(( CYCLE_COUNT + 1 ))
    local next_cycle_id="${CURRENT_CYCLE_ID}"

    # Determine if we should perform a Full Backup:
    # - If cycle_count == 0 or >= MAX_CYCLE_DAYS (15)
    # - If no parent snapshot exists or if parent snapshot is missing locally or on destination
    if [[ ${CYCLE_COUNT} -le 0 ]] || [[ ${CYCLE_COUNT} -ge ${MAX_CYCLE_DAYS} ]] || [[ -z "${PARENT_ROOT_SNAP}" ]] || [[ -z "${PARENT_HOME_SNAP}" ]] || [[ ! -d "${LOCAL_SNAP_DIR}/${PARENT_ROOT_SNAP}" ]] || [[ ! -d "${SNAPSHOT_DIR}/${PARENT_ROOT_SNAP}" ]]; then
        is_full_backup=true
        next_cycle_count=1
        next_cycle_id="cycle_${date_day}"
        log_info "Mode: FULL BACKUP (Cycle Day 1 - Cycle ID: ${next_cycle_id})"
    else
        log_info "Mode: INCREMENTAL BACKUP (Cycle Day ${next_cycle_count}/${MAX_CYCLE_DAYS} - Parent: ${PARENT_ROOT_SNAP})"
    fi

    # 2. Step: Create Read-Only Local Snapshots
    log_info "Creating read-only local snapshot for / -> ${local_root_snap}..."
    if [[ "${DRY_RUN}" == "false" ]]; then
        btrfs subvolume snapshot -r "${ROOT_MOUNT}" "${local_root_snap}"
    else
        echo "[DRY-RUN] btrfs subvolume snapshot -r ${ROOT_MOUNT} ${local_root_snap}"
    fi

    log_info "Creating read-only local snapshot for /home -> ${local_home_snap}..."
    if [[ "${DRY_RUN}" == "false" ]]; then
        btrfs subvolume snapshot -r "${HOME_MOUNT}" "${local_home_snap}"
    else
        echo "[DRY-RUN] btrfs subvolume snapshot -r ${HOME_MOUNT} ${local_home_snap}"
    fi

    # 3. Step: Send Snapshots to Target Backup Repository
    if [[ "${is_full_backup}" == "true" ]]; then
        log_info "Sending full root snapshot to external repository..."
        if [[ "${DRY_RUN}" == "false" ]]; then
            btrfs send "${local_root_snap}" | btrfs receive "${SNAPSHOT_DIR}/"
        else
            echo "[DRY-RUN] btrfs send ${local_root_snap} | btrfs receive ${SNAPSHOT_DIR}/"
        fi

        log_info "Sending full home snapshot to external repository..."
        if [[ "${DRY_RUN}" == "false" ]]; then
            btrfs send "${local_home_snap}" | btrfs receive "${SNAPSHOT_DIR}/"
        else
            echo "[DRY-RUN] btrfs send ${local_home_snap} | btrfs receive ${SNAPSHOT_DIR}/"
        fi
    else
        log_info "Sending incremental root diff (Parent: ${PARENT_ROOT_SNAP})..."
        if [[ "${DRY_RUN}" == "false" ]]; then
            btrfs send -p "${LOCAL_SNAP_DIR}/${PARENT_ROOT_SNAP}" "${local_root_snap}" | btrfs receive "${SNAPSHOT_DIR}/"
        else
            echo "[DRY-RUN] btrfs send -p ${LOCAL_SNAP_DIR}/${PARENT_ROOT_SNAP} ${local_root_snap} | btrfs receive ${SNAPSHOT_DIR}/"
        fi

        log_info "Sending incremental home diff (Parent: ${PARENT_HOME_SNAP})..."
        if [[ "${DRY_RUN}" == "false" ]]; then
            btrfs send -p "${LOCAL_SNAP_DIR}/${PARENT_HOME_SNAP}" "${local_home_snap}" | btrfs receive "${SNAPSHOT_DIR}/"
        else
            echo "[DRY-RUN] btrfs send -p ${LOCAL_SNAP_DIR}/${PARENT_HOME_SNAP} ${local_home_snap} | btrfs receive ${SNAPSHOT_DIR}/"
        fi
    fi

    # 4. Step: Backup Boot Partition, Partition Tables, Disk Metadata, and NVRAM
    log_info "Archiving /boot partition, partition layout, metadata, and EFIBOOTMGR..."
    local boot_archive="${BOOT_BACKUP_DIR}/boot_${date_day}.tar.zst"
    local efi_archive="${BOOT_BACKUP_DIR}/efibootmgr_${date_day}.txt"
    local blkid_archive="${BOOT_BACKUP_DIR}/blkid_${date_day}.txt"
    local lsblk_archive="${BOOT_BACKUP_DIR}/lsblk_${date_day}.txt"
    local sfdisk_archive="${BOOT_BACKUP_DIR}/sfdisk_${date_day}.txt"
    local fstab_archive="${BOOT_BACKUP_DIR}/fstab_${date_day}"

    if [[ "${DRY_RUN}" == "false" ]]; then
        tar --zstd -cpf "${boot_archive}" -C /boot .
        efibootmgr -v > "${efi_archive}" 2>/dev/null || true
        blkid > "${blkid_archive}" 2>/dev/null || true
        lsblk -f > "${lsblk_archive}" 2>/dev/null || true
        # Backup partition layout of the primary NVMe disk if present
        local nvme_disk
        nvme_disk=$(lsblk -no PKNAME "$(findmnt -no SOURCE / 2>/dev/null || echo '/dev/nvme0n1p2')" 2>/dev/null | head -n 1 || echo "")
        [[ -z "${nvme_disk}" ]] && nvme_disk="nvme0n1"
        [[ -b "/dev/${nvme_disk}" ]] && sfdisk -d "/dev/${nvme_disk}" > "${sfdisk_archive}" 2>/dev/null || true
        cp -a /etc/fstab "${fstab_archive}" 2>/dev/null || true
    else
        echo "[DRY-RUN] tar --zstd -cpf ${boot_archive} -C /boot ."
        echo "[DRY-RUN] efibootmgr -v > ${efi_archive}"
        echo "[DRY-RUN] blkid > ${blkid_archive}"
        echo "[DRY-RUN] lsblk -f > ${lsblk_archive}"
        echo "[DRY-RUN] sfdisk -d /dev/... > ${sfdisk_archive}"
        echo "[DRY-RUN] cp -a /etc/fstab ${fstab_archive}"
    fi

    # 5. Step: Clean up old local parent snapshots on the host disk
    if [[ -n "${PARENT_ROOT_SNAP}" ]] && [[ "${PARENT_ROOT_SNAP}" != "${new_root_snap}" ]]; then
        if [[ -d "${LOCAL_SNAP_DIR}/${PARENT_ROOT_SNAP}" ]]; then
            log_info "Removing superseded local root snapshot: ${LOCAL_SNAP_DIR}/${PARENT_ROOT_SNAP}"
            if [[ "${DRY_RUN}" == "false" ]]; then
                btrfs subvolume delete "${LOCAL_SNAP_DIR}/${PARENT_ROOT_SNAP}" || true
            fi
        fi
    fi
    if [[ -n "${PARENT_HOME_SNAP}" ]] && [[ "${PARENT_HOME_SNAP}" != "${new_home_snap}" ]]; then
        if [[ -d "${LOCAL_SNAP_DIR}/${PARENT_HOME_SNAP}" ]]; then
            log_info "Removing superseded local home snapshot: ${LOCAL_SNAP_DIR}/${PARENT_HOME_SNAP}"
            if [[ "${DRY_RUN}" == "false" ]]; then
                btrfs subvolume delete "${LOCAL_SNAP_DIR}/${PARENT_HOME_SNAP}" || true
            fi
        fi
    fi

    # 6. Step: Update Standby Bootable OS Clone and SSoT Metadata
    if [[ "${DRY_RUN}" == "false" ]]; then
        update_standby_bootable_system "${new_root_snap}" "${new_home_snap}"
    else
        echo "[DRY-RUN] update_standby_bootable_system ${new_root_snap} ${new_home_snap}"
    fi

    # 7. Step: If a new Full Backup was completed, safely prune previous cycles on external disk
    if [[ "${is_full_backup}" == "true" ]]; then
        prune_old_cycles "${next_cycle_id}"
    fi

    # 8. Step: Persist State & Update JSON Status
    if [[ "${DRY_RUN}" == "false" ]]; then
        save_state "${next_cycle_id}" "${next_cycle_count}" "${new_root_snap}" "${new_home_snap}"
    fi

    local backup_kind="incremental"
    if [[ "${is_full_backup}" == "true" ]]; then
        backup_kind="full"
    fi

    sync
    log_info "Backup completed successfully! [Type: ${backup_kind}, Cycle: Day ${next_cycle_count}/${MAX_CYCLE_DAYS}]"
    notify_desktop "Btrfs Backup Completed" "Backup completed successfully (${backup_kind}, Day ${next_cycle_count}/${MAX_CYCLE_DAYS})." "normal" "drive-harddisk"
    update_status_json "success" "Backup completed successfully (${backup_kind})." "${backup_kind}" "${next_cycle_count}" "${next_cycle_id}"
}

show_status() {
    read_state
    local current_status="idle"
    local current_msg="Drive connected and ready."
    local backup_type="none"

    local dev_part
    dev_part=$(blkid -U "${BACKUP_UUID}" 2>/dev/null || true)
    local active_mount=""
    if [[ -n "${dev_part}" ]]; then
        active_mount=$(findmnt -rn -t btrfs -S "${dev_part}" -o TARGET 2>/dev/null | head -n 1 || true)
    fi

    if systemctl is-active --quiet btrfs-backup.service 2>/dev/null || pgrep -f "btrfs-backup.sh --force" >/dev/null 2>&1; then
        current_status="running"
        current_msg="Backup process actively running..."
    elif [[ -n "${active_mount}" && -d "${active_mount}" ]]; then
        if [[ -f "${active_mount}/backup_state.json" ]] && command -v jq >/dev/null 2>&1; then
            current_status="idle"
            current_msg="Drive connected and ready."
            if [[ "${CYCLE_COUNT}" -eq 1 ]]; then
                backup_type="full"
            else
                backup_type="incremental"
            fi
        elif [[ -f "${active_mount}/status.json" ]] && command -v jq >/dev/null 2>&1; then
            current_status=$(jq -r '.status // "idle"' "${active_mount}/status.json" 2>/dev/null || echo "idle")
            backup_type=$(jq -r '.last_backup_type // "incremental"' "${active_mount}/status.json" 2>/dev/null || echo "incremental")
            current_msg=$(jq -r '.message // "Drive connected."' "${active_mount}/status.json" 2>/dev/null || echo "Drive connected.")
        fi
    elif [[ -n "${dev_part}" ]]; then
        if [[ -f "${STATUS_JSON}" ]] && command -v jq >/dev/null 2>&1; then
            backup_type=$(jq -r '.last_backup_type // "incremental"' "${STATUS_JSON}" 2>/dev/null || echo "incremental")
        fi
        current_status="idle"
        current_msg="Drive connected (unmounted)."
    else
        current_status="disconnected"
        current_msg="External backup drive absent/disconnected."
    fi

    update_status_json "${current_status}" "${current_msg}" "${backup_type}" "${CYCLE_COUNT:-0}" "${CURRENT_CYCLE_ID:-none}"
}

# ------------------------------------------------------------------------------
# Systemd Installation Helper
# ------------------------------------------------------------------------------
install_systemd() {
    require_root
    log_info "Installing systemd service and timer units..."

    local service_path="/etc/systemd/system/btrfs-backup.service"
    local timer_path="/etc/systemd/system/btrfs-backup.timer"
    local script_path="${USER_HOME}/.config/scripts/btrfs-backup.sh"

    if [[ ! -f "${script_path}" ]]; then
        # Fallback to current script path
        script_path="$(realpath "$0")"
    fi

    log_info "Writing ${service_path} (Target: ${script_path})..."
    cat <<EOF > "${service_path}"
[Unit]
Description=Btrfs Live Backup and 15-Day Incremental Cycle
After=local-fs.target

[Service]
Type=oneshot
ExecStart=${script_path}
StandardOutput=journal
StandardError=journal
Nice=19
IOSchedulingClass=idle

[Install]
WantedBy=multi-user.target
EOF

    local schedule="*-*-* 22:00:00"
    if [[ -f "${timer_path}" ]]; then
        local existing_schedule
        existing_schedule=$(grep -E '^[[:space:]]*OnCalendar[[:space:]]*=' "${timer_path}" | tail -n 1 | cut -d= -f2- | xargs || true)
        if [[ -n "${existing_schedule}" ]]; then
            schedule="${existing_schedule}"
            log_info "Preserving existing timer schedule: ${schedule}"
        fi
    fi

    log_info "Writing ${timer_path} (Scheduled: ${schedule})..."
    cat <<EOF > "${timer_path}"
[Unit]
Description=Daily Btrfs Live Backup Timer

[Timer]
OnCalendar=${schedule}
Persistent=true
RandomizedDelaySec=15m

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload
    systemctl enable --now btrfs-backup.timer
    log_info "Systemd units installed and timer activated successfully!"
    echo "✓ Timer active: $(systemctl is-active btrfs-backup.timer)"
}

# ------------------------------------------------------------------------------
# Systemd Timer Schedule Editor Helper
# ------------------------------------------------------------------------------
edit_schedule() {
    require_root
    local timer_path="/etc/systemd/system/btrfs-backup.timer"

    if [[ ! -f "${timer_path}" ]]; then
        log_warn "Timer file ${timer_path} not found. Running systemd installer first..."
        install_systemd
    fi

    local editor="${EDITOR:-${VISUAL:-}}"
    if [[ -z "${editor}" ]]; then
        if command -v nvim >/dev/null 2>&1; then
            editor="nvim"
        elif command -v vim >/dev/null 2>&1; then
            editor="vim"
        elif command -v nano >/dev/null 2>&1; then
            editor="nano"
        else
            editor="vi"
        fi
    fi

    log_info "Opening ${timer_path} with ${editor}..."
    "${editor}" "${timer_path}"

    log_info "Reloading systemd daemon and restarting btrfs-backup.timer..."
    systemctl daemon-reload
    systemctl restart btrfs-backup.timer

    echo ""
    echo "✓ Timer reloaded successfully!"
    echo "✓ Current status:"
    systemctl status btrfs-backup.timer --no-pager -l || true
    echo ""
    echo "✓ Next scheduled execution:"
    systemctl list-timers btrfs-backup.timer --no-pager || true
}

# ------------------------------------------------------------------------------
# Help & Argument Parsing
# ------------------------------------------------------------------------------
show_help() {
    cat <<EOF
Usage: btrfs-backup.sh [OPTIONS]

Options:
  -f, --force            Bypass the 24-hour cooldown and perform an immediate backup
  -d, --dry-run          Simulate all operations without modifying disk state
  -s, --status           Display the current JSON backup status and cycle details
  -p, --probe            Temporarily mount and probe drive stats on demand, then unmount
      --install-systemd  Install and enable systemd service and daily timer
      --edit-schedule    Open systemd timer file in editor to change backup schedule
  -h, --help             Display this help message

Examples:
  sudo btrfs-backup.sh                   # Standard run (honors 24h cooldown)
  sudo btrfs-backup.sh --force           # Immediate instant backup
  sudo btrfs-backup.sh --dry-run         # Dry-run test of backup actions
  sudo btrfs-backup.sh --probe           # Probe stats & unmount
  sudo btrfs-backup.sh --install-systemd # Setup & enable systemd timer
  sudo btrfs-backup.sh --edit-schedule   # Edit timer schedule and reload
  btrfs-backup.sh --status               # View JSON status for widget/scripting
EOF
}

# Parse CLI arguments
INSTALL_SYSTEMD=false
EDIT_SCHEDULE=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        -f|--force)
            FORCE_RUN=true
            shift
            ;;
        -d|--dry-run)
            DRY_RUN=true
            shift
            ;;
        -s|--status)
            STATUS_ONLY=true
            shift
            ;;
        -p|--probe)
            PROBE_ONLY=true
            shift
            ;;
        --install-systemd)
            INSTALL_SYSTEMD=true
            shift
            ;;
        --edit-schedule)
            EDIT_SCHEDULE=true
            shift
            ;;
        -h|--help)
            show_help
            exit 0
            ;;
        run)
            # Default run action
            shift
            ;;
        *)
            echo "Unknown argument: $1"
            show_help
            exit 1
            ;;
    esac
done

# Main dispatch
if [[ "${STATUS_ONLY}" == "true" ]]; then
    show_status
    exit 0
elif [[ "${PROBE_ONLY}" == "true" ]]; then
    probe_and_update_state
    exit 0
elif [[ "${INSTALL_SYSTEMD}" == "true" ]]; then
    install_systemd
    exit 0
elif [[ "${EDIT_SCHEDULE}" == "true" ]]; then
    edit_schedule
    exit 0
else
    run_backup
fi
