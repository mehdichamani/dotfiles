#!/usr/bin/env fish
# ==============================================================================
# WinApps Controller & Hyprland Socket2 Integration for Omarchy Linux
# ==============================================================================

set SCRIPT_DIR (path resolve (dirname (status filename)))
set SECRETS_FILE "$SCRIPT_DIR/.env"
set ENV_FILE "$SCRIPT_DIR/.env"
set DAEMON_SCRIPT "$SCRIPT_DIR/winapps_daemon.py"
set CMD_SOCK "$HOME/.config/winapps/daemon.sock"
set STATE_DIR "$XDG_RUNTIME_DIR/winapps"
if test -z "$XDG_RUNTIME_DIR"
    set STATE_DIR "/run/user/"(id -u)"/winapps"
end
set STATE_FILE "$STATE_DIR/state.json"
set LOG_DIR "$HOME/.local/state/winapps"
set ICON_FILE "$SCRIPT_DIR/winapps.png"
set SYSTEMD_UNIT "$HOME/.config/systemd/user/winapps-idle.service"
set TEMP_SECRETS_FILE "$SCRIPT_DIR/temp.env"
set TEMP_COMPOSE_FILE "$SCRIPT_DIR/compose.temp.yml"
set TEMP_CONTAINER "WinAppsTemp"
set TEMP_SHARED_DIR "$HOME/WinAppsTemp-Shared"
# Golden image of the disposable VM (whole storage volume), captured by
# temp-snapshot and restored by temp-up. Machine-local data, never in git;
# override with WINAPPS_TEMP_GOLDEN_DIR in the environment or .env.
set TEMP_GOLDEN_DIR_DEFAULT "$HOME/.local/state/winapps/temp-golden"

# Load and validate the local .env file
function load_local_env
    if test -f "$ENV_FILE"
        for line in (cat "$ENV_FILE")
            set -l trimmed (string trim "$line")
            if test -n "$trimmed"; and not string match -q '#*' "$trimmed"
                set -l kv (string split -m 1 = "$trimmed")
                if test (count $kv) -eq 2
                    set -gx $kv[1] (string trim -c '"\' ' "$kv[2]")
                end
            end
        end
    end
    set -g ISO_PATH "$WINAPPS_ISO_PATH"
    set -g TEMP_ISO_PATH "$WINAPPS_TEMP_ISO_PATH"
    set -g PROGRAMS_DIR "$WINAPPS_PROGRAMS_DIR"
end

load_local_env

# True when the local .env selects the native Proxmox VE backend instead of
# Docker on this machine. Backend-specific lifecycle commands are delegated to
# winapps_pve_cli.py; the Docker code paths below stay untouched.
function _is_proxmox_backend
    test (string lower -- "$WINAPPS_BACKEND") = "proxmox"
end

# --- First-run local configuration -------------------------------------------
# Machine-local paths and passwords are NEVER stored in chezmoi/git: paths go
# to the local (ignored) .env next to this script, and passwords are generated
# randomly per machine into that same .env (permanent VM) and temp.env
# (disposable VM), mode 600. On a new machine the wizard simply asks again;
# nothing needs to be synced - keep them out of sm/chezmoi on purpose.

function _ask_validated_path
    # $argv[1]=label $argv[2]=current value (Enter accepts) $argv[3]=file|dir
    # Result is returned in $ASKED_PATH; returns 1 on EOF/aborted/invalid input.
    set -l label $argv[1]
    set -l current $argv[2]
    set -l kind $argv[3]
    set -g ASKED_PATH ""
    # NOTE: compute the prompt first and keep `read` directly in the loop.
    # Fish's `read` inside an else-block silently returns an empty value when
    # stdin is not a TTY, which would break both piped and interactive input.
    set -l prompt "$label: "
    if test -n "$current"
        set prompt "$label [$current]: "
    end
    for attempt in (seq 1 3)
        set -l reply ""
        if not read -l -P "$prompt" reply
            _log_error "No input received for $label. Run './setup.fish init' in a terminal to configure paths."
            return 1
        end
        test -z "$reply"; and set reply "$current"
        if test -z "$reply"
            _log_warn "A value is required for $label."
            continue
        end
        if test "$kind" = "file"
            if test -f "$reply"
                set -g ASKED_PATH "$reply"
                return 0
            end
            _log_warn "File not found: $reply"
        else
            if test -d "$reply"
                set -g ASKED_PATH "$reply"
                return 0
            end
            _log_warn "Directory not found: $reply"
        end
    end
    _log_error "Could not get a valid value for $label after 3 attempts."
    return 1
end

function _ask_username
    # $argv[1]=suggested username (Enter accepts). Result in $ASKED_USERNAME.
    set -l current $argv[1]
    test -z "$current"; and set current "$USER"
    set -g ASKED_USERNAME ""
    for attempt in (seq 1 3)
        set -l reply ""
        if not read -l -P "Windows username [$current]: " reply
            _log_error "No input received for the Windows username. Run './setup.fish init' in a terminal."
            return 1
        end
        test -z "$reply"; and set reply "$current"
        if test -n "$reply"
            set -g ASKED_USERNAME "$reply"
            return 0
        end
        _log_warn "A username is required."
    end
    return 1
end

function _write_local_env
    # $argv[1]=main ISO $argv[2]=temp ISO $argv[3]=programs dir $argv[4]=username
    # .env also carries the permanent VM's USERNAME/PASSWORD (SECRETS_FILE is
    # the same file): preserve them across a rewrite of the path entries.
    set -l keep_user ""
    set -l keep_pass ""
    if test -f "$ENV_FILE"
        set keep_user (grep '^USERNAME=' "$ENV_FILE" 2>/dev/null | cut -d= -f2-)
        set keep_pass (grep '^PASSWORD=' "$ENV_FILE" 2>/dev/null | cut -d= -f2-)
    end
    set -l extra ""
    if test -f "$ENV_FILE"
        set extra (grep -v -E '^(WINAPPS_ISO_PATH|WINAPPS_TEMP_ISO_PATH|WINAPPS_PROGRAMS_DIR|WINAPPS_USERNAME|USERNAME|PASSWORD)=' "$ENV_FILE" 2>/dev/null)
    end
    printf "WINAPPS_ISO_PATH=%s\nWINAPPS_TEMP_ISO_PATH=%s\nWINAPPS_PROGRAMS_DIR=%s\nWINAPPS_USERNAME=%s\n" $argv[1] $argv[2] $argv[3] $argv[4] >"$ENV_FILE"
    if test -n "$keep_user"
        printf "USERNAME=%s\n" "$keep_user" >>"$ENV_FILE"
    end
    if test -n "$keep_pass"
        printf "PASSWORD=%s\n" "$keep_pass" >>"$ENV_FILE"
    end
    for line in $extra
        printf "%s\n" "$line" >>"$ENV_FILE"
    end
    chmod 600 "$ENV_FILE"
    load_local_env
end

function init_env
    # `init_env --force` re-asks every path (Enter accepts the current value);
    # plain `init_env` only fills in values that are missing.
    set -l force 0
    contains -- --force $argv; and set force 1
    load_local_env

    set -l iso_path "$ISO_PATH"
    set -l temp_iso_path "$TEMP_ISO_PATH"
    set -l programs_dir "$PROGRAMS_DIR"

    if test $force -eq 1 -o -z "$iso_path"
        _ask_validated_path "Main Windows ISO path" "$iso_path" file; or return 1
        set iso_path "$ASKED_PATH"
    end
    if test $force -eq 1 -o -z "$temp_iso_path"
        _ask_validated_path "Disposable (temp) Windows ISO path" "$temp_iso_path" file; or return 1
        set temp_iso_path "$ASKED_PATH"
    end
    if test $force -eq 1 -o -z "$programs_dir"
        _ask_validated_path "Programs directory path" "$programs_dir" dir; or return 1
        set programs_dir "$ASKED_PATH"
    end

    set -l win_user "$WINAPPS_USERNAME"
    test -z "$win_user"; and set win_user "$USER"
    if not test -f "$SECRETS_FILE"; or not test -f "$TEMP_SECRETS_FILE"
        _ask_username "$win_user"; or return 1
        set win_user "$ASKED_USERNAME"
    end

    _write_local_env "$iso_path" "$temp_iso_path" "$programs_dir" "$win_user"
    check_secrets
    check_secrets_temp
    _log_success "Local configuration written to $ENV_FILE (kept outside chezmoi/git)."
    _log_success "Secrets are stored per-machine in .env / temp.env in this folder (mode 600); passwords were generated randomly where missing and are never printed."
end

function ensure_local_env
    load_local_env
    if test -n "$ISO_PATH" -a -f "$ISO_PATH" -a -n "$TEMP_ISO_PATH" -a -f "$TEMP_ISO_PATH" -a -n "$PROGRAMS_DIR" -a -d "$PROGRAMS_DIR"
        return 0
    end
    if test -z "$ISO_PATH" -o -z "$TEMP_ISO_PATH" -o -z "$PROGRAMS_DIR"
        init_env
        return $status
    end
    _log_error "A path configured in $ENV_FILE no longer exists. Run './setup.fish init' to update it."
    return 1
end

function _log_info
    echo (set_color cyan)"[INFO] "(set_color normal)$argv
end

function _log_success
    echo (set_color green)"[SUCCESS] "(set_color normal)$argv
end

function _log_warn
    echo (set_color yellow)"[WARN] "(set_color normal)$argv
end

function _log_error
    echo (set_color red)"[ERROR] "(set_color normal)$argv
end

# 1. Install prerequisites and configure groups
function install_deps
    if _is_proxmox_backend
        _log_info "Installing Proxmox backend prerequisites on Omarchy/Arch (no Docker/KVM needed locally)..."
        sudo pacman -S --needed --noconfirm freerdp libnotify jq python openssh
        _log_success "Proxmox backend prerequisites installed."
        return 0
    end
    _log_info "Checking and installing prerequisites on Omarchy/Arch..."
    sudo pacman -S --needed --noconfirm docker freerdp libnotify jq python

    _log_info "Adding the user to the docker and kvm groups..."
    sudo usermod -aG docker,kvm $USER
    sudo systemctl enable --now docker

    _log_success "Prerequisites installed and enabled successfully."
    _log_warn "If you were just added to the groups, log out and back in once."
end

# 2. Check/create secrets (per-machine, random, never in repo, never printed)
function ensure_secret_file
    # $argv[1]=secret file $argv[2]=username (empty falls back to $USER)
    # The file may already exist without the secret keys (the shared .env
    # with path entries): append only what is missing, never rewrite others.
    set -l file $argv[1]
    set -l uname $argv[2]
    test -z "$uname"; and set uname "$USER"
    set -l have_user ""
    set -l have_pass ""
    if test -f "$file"
        set have_user (grep '^USERNAME=' "$file" 2>/dev/null | cut -d= -f2-)
        set have_pass (grep '^PASSWORD=' "$file" 2>/dev/null | cut -d= -f2-)
    end
    if test -n "$have_user"; and test -n "$have_pass"
        return 0
    end
    _log_warn "Secret entries missing in $file; generating a random password"
    if not test -f "$file"
        mkdir -p (dirname "$file")
    end
    if test -z "$have_user"
        printf "USERNAME=%s\n" "$uname" >>"$file"
    end
    if test -z "$have_pass"
        set -l generated_pwd (python3 -c "import secrets, string; print(''.join(secrets.choice(string.ascii_letters + string.digits) for _ in range(8)))")
        printf "PASSWORD=%s\n" "$generated_pwd" >>"$file"
    end
    chmod 600 "$file"
    _log_success "Secret entries ensured in $file (mode 600)"
end

function check_secrets
    set -l uname "$WINAPPS_USERNAME"
    test -z "$uname"; and set uname "$USER"
    ensure_secret_file "$SECRETS_FILE" "$uname"
end

function check_secrets_temp
    set -l uname "$WINAPPS_USERNAME"
    test -z "$uname"; and set uname "$USER"
    ensure_secret_file "$TEMP_SECRETS_FILE" "$uname"
end

function get_secret
    set -l key $argv[1]
    set -l file "$SECRETS_FILE"
    if test (count $argv) -ge 2
        set file $argv[2]
    end
    grep "^$key=" "$file" | cut -d'=' -f2-
end

function _container_status
    docker inspect -f '{{.State.Status}}' $argv[1] 2>/dev/null
end

# Full system and prerequisite health check
function check_environment
    echo (set_color cyan)"===================================================="(set_color normal)
    echo (set_color cyan)"       WinApps environment health check          "(set_color normal)
    echo (set_color cyan)"===================================================="(set_color normal)
    set -l has_error 0

    # Local paths (.env) are per-machine and never stored in chezmoi: on first
    # run the init wizard asks for them in this terminal.
    if not ensure_local_env
        _log_warn "Local configuration (.env) is incomplete; run this in a terminal to set paths: ./setup.fish init"
        set has_error 1
    end

    # 1. Check system packages
    echo ""
    echo (set_color yellow)"[1/7] Checking required packages and commands:"(set_color normal)
    set -l required_cmds docker jq python3 notify-send
    for cmd in $required_cmds
        if type -q $cmd
            echo "  ✔ $cmd: "(set_color green)"found"(set_color normal)
        else
            echo "  ✘ $cmd: "(set_color red)"not found! Please run ./setup.fish deps."(set_color normal)
            set has_error 1
        end
    end

    if type -q xfreerdp3
        echo "  ✔ FreeRDP (xfreerdp3): "(set_color green)"found"(set_color normal)
    else if type -q xfreerdp
        echo "  ✔ FreeRDP (xfreerdp): "(set_color green)"found"(set_color normal)
    else
        echo "  ✘ FreeRDP (xfreerdp/xfreerdp3): "(set_color red)"not found! Please run ./setup.fish deps."(set_color normal)
        set has_error 1
    end

    # 2. Check KVM access
    echo ""
    echo (set_color yellow)"[2/7] Checking KVM hardware acceleration:"(set_color normal)
    if test -c /dev/kvm
        if test -r /dev/kvm -a -w /dev/kvm
            echo "  ✔ /dev/kvm: "(set_color green)"present and readable/writable"(set_color normal)
        else
            echo "  ⚠ /dev/kvm: "(set_color yellow)"present, but the user has no direct access (check kvm group membership)"(set_color normal)
        end
    else
        echo "  ✘ /dev/kvm: "(set_color red)"not found! Virtualization is disabled in BIOS or the kvm module is not loaded."(set_color normal)
        set has_error 1
    end

    # 3. Check Docker service and access
    echo ""
    echo (set_color yellow)"[3/7] Checking Docker service:"(set_color normal)
    if docker info &>/dev/null
        echo "  ✔ Docker: "(set_color green)"service is running and access is allowed"(set_color normal)
    else
        echo "  ✘ Docker: "(set_color red)"cannot connect to the Docker daemon! (Is the service running and is the user in the docker group?)"(set_color normal)
        set has_error 1
    end

    # 4. Check Docker image
    echo ""
    echo (set_color yellow)"[4/7] Checking Docker image (dockur/windows):"(set_color normal)
    if docker image inspect ghcr.io/dockur/windows:latest &>/dev/null
        echo "  ✔ Docker image ghcr.io/dockur/windows:latest: "(set_color green)"present and ready in the Docker cache"(set_color normal)
    else
        echo "  ⚠ Docker image not in cache. Checking for the offline backup file..."
        set -l tar_path "$PROGRAMS_DIR/docker-images/dockurr_windows_latest.tar"
        if test -f "$tar_path"
            echo "  ✔ Offline image file found on external disk: "(set_color green)"$tar_path"(set_color normal)
        else
            echo "  ✘ Offline image file not found on external disk either!"(set_color red)" ($tar_path)"(set_color normal)
            set has_error 1
        end
    end

    # 5. Check the local .env file and path variables
    echo ""
    echo (set_color yellow)"[5/7] Checking local env config file (.env):"(set_color normal)
    if test -f "$ENV_FILE"
        echo "  ✔ .env file: "(set_color green)"found ($ENV_FILE)"(set_color normal)
        load_local_env

        # Check the required keys in .env
        if test -z "$WINAPPS_ISO_PATH"
            echo "  ✘ WINAPPS_ISO_PATH entry: "(set_color red)"is not defined in the .env file!"(set_color normal)
            set has_error 1
        else
            echo "  ✔ WINAPPS_ISO_PATH: "(set_color green)"$WINAPPS_ISO_PATH"(set_color normal)
        end

        if test -z "$WINAPPS_PROGRAMS_DIR"
            echo "  ✘ WINAPPS_PROGRAMS_DIR entry: "(set_color red)"is not defined in the .env file!"(set_color normal)
            set has_error 1
        else
            echo "  ✔ WINAPPS_PROGRAMS_DIR: "(set_color green)"$WINAPPS_PROGRAMS_DIR"(set_color normal)
        end
    else
        echo "  ✘ .env file: "(set_color red)"not found! ($ENV_FILE)"(set_color normal)
        echo "     Paths are machine-local and never stored in the repo; run this in a terminal:"
        echo "     ./setup.fish init"
        set has_error 1
    end

    # 6. Check ISO file and programs directory paths
    echo ""
    echo (set_color yellow)"[6/7] Checking ISO file and programs directory paths:"(set_color normal)
    if test -n "$ISO_PATH" -a -f "$ISO_PATH"
        set -l iso_size (numfmt --to=iec (stat -c %s "$ISO_PATH" 2>/dev/null) 2>/dev/null)
        test -z "$iso_size"; and set iso_size "present"
        echo "  ✔ ISO file: "(set_color green)"found ($iso_size) -> $ISO_PATH"(set_color normal)
    else
        echo "  ✘ ISO file: "(set_color red)"not found at path $ISO_PATH!"(set_color normal)
        set has_error 1
    end

    if test -n "$TEMP_ISO_PATH" -a -f "$TEMP_ISO_PATH"
        set -l temp_iso_size (numfmt --to=iec (stat -c %s "$TEMP_ISO_PATH" 2>/dev/null) 2>/dev/null)
        test -z "$temp_iso_size"; and set temp_iso_size "present"
        echo "  ✔ Temp ISO file: "(set_color green)"found ($temp_iso_size) -> $TEMP_ISO_PATH"(set_color normal)
    else
        echo "  ⚠ Temp ISO is not configured/found (only needed for temp-* commands; run ./setup.fish init)"
    end

    if test -n "$PROGRAMS_DIR" -a -d "$PROGRAMS_DIR"
        echo "  ✔ Programs directory: "(set_color green)"found -> $PROGRAMS_DIR"(set_color normal)
    else
        echo "  ✘ Programs directory: "(set_color red)"not found at path $PROGRAMS_DIR!"(set_color normal)
        set has_error 1
    end

    # 7. Check secrets
    echo ""
    echo (set_color yellow)"[7/7] Checking secret files and local variables:"(set_color normal)
    if test -f "$SECRETS_FILE"
        echo "  ✔ Secret file: "(set_color green)"found ($SECRETS_FILE)"(set_color normal)
        set -l u (get_secret USERNAME)
        if test -n "$u"
            echo "     Configured username: "(set_color cyan)"$u"(set_color normal)
        end
    else
        echo "  ⚠ Secret file does not exist yet; it will be created automatically on first ./setup.fish up or check."
        check_secrets
    end
    if not test -f "$TEMP_SECRETS_FILE"
        check_secrets_temp
    end

    echo ""
    echo (set_color cyan)"===================================================="(set_color normal)
    if test $has_error -eq 0
        _log_success "All prerequisites and files verified. The system is ready to start!"
        return 0
    else
        _log_warn "Some items need attention."
        return 1
    end
end

# Btrfs NOCOW for a freshly created (still empty) Docker volume: the QEMU
# disk image must not be Copy-on-Write on Btrfs or Windows Setup/install I/O
# suffers badly. This only works before any data is written, so it runs when
# the volume is first created; an existing volume keeps its current flags.
function ensure_btrfs_nocow
    # $argv[1]=docker volume name $argv[2]=compose project name (for labels)
    # $argv[3] (optional) = "skip" to create the volume without NOCOW. Used
    # when restoring a golden image: Btrfs refuses reflink clones involving
    # NOCOW extents on either side, and a restored disk gains little from
    # NOCOW (guest writes go to existing extents either way).
    set -l vol $argv[1]
    set -l project $argv[2]
    set -l skip_nocow false
    if test "$argv[3]" = "skip"
        set skip_nocow true
    end
    if docker volume inspect "$vol" &>/dev/null
        _log_info "Docker volume $vol already exists; leaving its filesystem flags unchanged (NOCOW applies only to a freshly created empty volume)."
        return 0
    end
    # Create with Compose's own labels so a later `compose down -v` still
    # treats this as a Compose-managed volume and removes it with the project.
    if not docker volume create --label com.docker.compose.project="$project" --label com.docker.compose.volume=data "$vol" &>/dev/null
        _log_warn "Could not pre-create Docker volume $vol; Compose will report any real error."
        return 0
    end
    set -l mountpoint (docker volume inspect -f '{{.Mountpoint}}' "$vol")
    if test "$skip_nocow" = "true"
        _log_info "Volume $vol created empty; leaving it CoW (golden reflink restore)."
        return 0
    end
    if test -t 0
        _log_info "New volume $vol created empty. Setting Btrfs NOCOW on $mountpoint (sudo may ask for your password)..."
        if sudo chattr +C "$mountpoint"
            _log_success "Btrfs NOCOW set on $mountpoint"
        else
            _log_warn "Could not set NOCOW (not Btrfs, or sudo was cancelled); continuing. Manual command: sudo chattr +C $mountpoint"
        end
    else if docker run --rm --cap-add LINUX_IMMUTABLE -v "$vol:/v" --entrypoint chattr ghcr.io/dockur/windows:latest +C /v &>/dev/null
        _log_success "Btrfs NOCOW set on $mountpoint (via helper container; no TTY for sudo)."
    else
        _log_warn "New volume $vol was created but NOCOW was not set (no terminal for sudo). Before data is written, run manually: sudo chattr +C $mountpoint"
    end
end

# Load the offline Docker image from external disk if needed
function ensure_offline_image
    if not docker image inspect ghcr.io/dockur/windows:latest &>/dev/null
        set -l tar_path "$PROGRAMS_DIR/docker-images/dockurr_windows_latest.tar"
        if test -f "$tar_path"
            _log_info "Docker image not present locally. Loading it from the external disk..."
            set -l loaded_out (docker load -i "$tar_path")
            set -l img_id (echo $loaded_out | grep -o 'sha256:[a-f0-9]*' | head -n 1)
            if test -n "$img_id"
                docker tag "$img_id" ghcr.io/dockur/windows:latest
                docker tag "$img_id" dockur/windows:latest
                _log_success "Offline image loaded and tagged successfully."
            end
        end
    end
end

# Manage the Python monitoring daemon
function ensure_daemon
    # Prefer the systemd user unit (restart on failure + journald logs).
    if test -f "$SYSTEMD_UNIT"
        systemctl --user daemon-reload &>/dev/null
        if systemctl --user enable --now winapps-idle.service &>/dev/null
            return 0
        end
        _log_warn "systemd daemon service did not start; falling back to direct execution."
    end

    if not pgrep -f "$DAEMON_SCRIPT" &>/dev/null
        _log_info "Starting the event-driven Hyprland monitoring daemon..."
        mkdir -p "$LOG_DIR"
        nohup python3 "$DAEMON_SCRIPT" </dev/null >>"$LOG_DIR/daemon.log" 2>&1 &
        disown
    end
end

function stop_daemon
    if test -f "$SYSTEMD_UNIT"
        systemctl --user stop winapps-idle.service &>/dev/null
    end
    set -l pid (pgrep -f "$DAEMON_SCRIPT")
    if test -n "$pid"
        kill -TERM $pid &>/dev/null
    end
end

# --- Disposable VM (WinAppsTemp) ---------------------------------------------
# Separate Compose project/volume/ports/secrets. Every temp-up wipes the
# previous disk volume first, so a bare `docker restart` mid-session keeps the
# current install (needed for the guest reboot during first install), while
# the supported lifecycle below always starts fresh. temp-up restores the
# golden image captured by temp-snapshot when one exists (seconds; a reflink
# copy of the whole storage volume, dockur state files included), and only
# installs from ISO when no valid golden exists or --from-iso is given.
# temp-down always wipes the session disk; the golden image itself is never
# touched by temp-up/temp-down. The idle daemon only ever manages the
# permanent WinApps container.

function temp_golden_dir
    if test -n "$WINAPPS_TEMP_GOLDEN_DIR"
        echo "$WINAPPS_TEMP_GOLDEN_DIR"
    else
        echo "$TEMP_GOLDEN_DIR_DEFAULT"
    end
end

function temp_golden_valid
    set -l gdir (temp_golden_dir)
    test -f "$gdir/storage/data.img"; and test -s "$gdir/storage/data.img"; and test -f "$gdir/meta.json"
end

function _temp_golden_transfer
    # Copy a whole storage tree between the temp volume and the golden dir
    # via a one-off container (root inside, reflink without host sudo).
    # $argv[1]=docker -v spec (source)  $argv[2]=docker -v spec (dest)
    # $argv[3]=source path in container $argv[4]=dest path in container
    # Prints the copy mode used (reflink-always|reflink-auto|plain) on stdout.
    set -l script "cp -a --reflink=always $argv[3]/. $argv[4]/ 2>/dev/null && echo reflink-always || { cp -a --reflink=auto $argv[3]/. $argv[4]/ 2>/dev/null && echo reflink-auto || { cp -a $argv[3]/. $argv[4]/ && echo plain; }; }"
    docker run --rm --entrypoint sh -v "$argv[1]" -v "$argv[2]" ghcr.io/dockur/windows:latest -c "$script"
end

function temp_up
    check_secrets_temp
    set -l main_status (_container_status WinApps)
    if test "$main_status" = "running"; or test "$main_status" = "paused"
        _log_error "The permanent WinApps is running and exclusive mode is active. Stop it first: ./setup.fish down"
        return 1
    end
    if not ensure_local_env
        return 1
    end
    if not test -f "$TEMP_ISO_PATH"
        _log_error "Temp ISO file not found: $TEMP_ISO_PATH (run: ./setup.fish init)"
        return 1
    end
    if not test -d "$PROGRAMS_DIR"
        _log_error "Programs directory not found: $PROGRAMS_DIR (run: ./setup.fish init)"
        return 1
    end
    ensure_offline_image
    mkdir -p "$TEMP_SHARED_DIR"

    set -l from_iso false
    for a in $argv
        if test "$a" = "--from-iso"
            set from_iso true
        end
    end
    set -l gdir (temp_golden_dir)
    set -l use_golden false
    if test "$from_iso" = "true"
        _log_info "--from-iso given: installing fresh from ISO (golden image ignored)."
    else if temp_golden_valid
        set use_golden true
    else
        _log_warn "No valid golden image at $gdir/storage — installing fresh from ISO (~6 min). Capture one after a clean install with: ./setup.fish temp-snapshot"
    end

    if test (_container_status $TEMP_CONTAINER) = "paused"
        docker unpause $TEMP_CONTAINER &>/dev/null
    end
    if test "$use_golden" = "true"
        _log_info "Wiping the previous disposable disk and restoring the golden image..."
    else
        _log_info "Wiping the previous disposable VM disk and starting a fresh install..."
    end
    docker compose -p winapps-temp -f "$TEMP_COMPOSE_FILE" down -v -t 120 --remove-orphans &>/dev/null
    docker volume rm -f winapps-temp_data &>/dev/null
    if test "$use_golden" = "true"
        # No NOCOW here: Btrfs refuses reflink clones involving NOCOW
        # extents, and a restored disk gains little from NOCOW anyway.
        ensure_btrfs_nocow winapps-temp_data winapps-temp skip
    else
        ensure_btrfs_nocow winapps-temp_data winapps-temp
    end
    if test "$use_golden" = "true"
        set -l copy_mode (_temp_golden_transfer "$gdir/storage:/src:ro" "winapps-temp_data:/dst" /src /dst)
        set -l copy_status $status
        if test $copy_status -ne 0
            _log_warn "Golden restore failed; recreating an empty disk and falling back to a fresh ISO install."
            docker volume rm -f winapps-temp_data &>/dev/null
            ensure_btrfs_nocow winapps-temp_data winapps-temp
            set use_golden false
        else
            _log_success "Golden image restored (copy mode: $copy_mode)."
        end
    end
    docker compose -p winapps-temp -f "$TEMP_COMPOSE_FILE" up -d; or return 1
    echo ""
    echo "Disposable VM web console: http://127.0.0.1:8007"
    if test "$use_golden" = "true"
        echo "   Restored from the golden image — booting the installed system (no ISO install)."
    else
        echo "   Note: the first boot performs a full Windows install from ISO; this takes a few minutes."
    end
end

function temp_down
    if test (_container_status $TEMP_CONTAINER) = "paused"
        docker unpause $TEMP_CONTAINER &>/dev/null
    end
    _log_info "Stopping the disposable VM and wiping its disk completely..."
    docker compose -p winapps-temp -f "$TEMP_COMPOSE_FILE" down -v -t 120 --remove-orphans; or return 1
    docker volume rm -f winapps-temp_data &>/dev/null
    _log_success "Disposable VM stopped and its disk wiped."
end

function temp_reset
    temp_up
end

function temp_snapshot
    # Capture the current disposable disk as the golden image: the whole
    # storage volume (data.img plus dockur's windows.ver/.mac/.vars/...),
    # so temp-up later restores the identical machine in seconds instead of
    # reinstalling from ISO. The guest is shut down cleanly first (never
    # wiped). An existing golden is replaced only with --force or an
    # interactive confirmation. The copy runs in a one-off container
    # (reflink without host sudo); the raw disk image is verified with
    # qemu-img info (raw has no internal check) + sha256 pinned in
    # meta.json for the bar widget.
    set -l force false
    for a in $argv
        if test "$a" = "--force"
            set force true
        end
    end
    ensure_offline_image
    set -l gdir (temp_golden_dir)
    set -l cont_status (_container_status $TEMP_CONTAINER)
    if test "$cont_status" = "none"
        if not docker volume inspect winapps-temp_data &>/dev/null
            _log_error "No disposable disk to snapshot. Run './setup.fish temp-up' first, then capture the golden."
            return 1
        end
    end
    set -l main_status (_container_status WinApps)
    if test "$main_status" = "running"; or test "$main_status" = "paused"
        _log_error "The permanent WinApps is running (exclusive mode) — refusing to snapshot the disposable disk."
        return 1
    end
    if test -f "$gdir/storage/data.img"; and test "$force" = "false"
        if test -t 0
            set -l reply ""
            read -l -P "A golden image already exists at $gdir. Replace it? [y/N] " reply
            if not string match -qi -- 'y*' "$reply"
                _log_info "Snapshot cancelled."
                return 1
            end
        else
            _log_error "A golden image already exists at $gdir. Re-run with --force to replace it."
            return 1
        end
    end
    if test "$cont_status" = "paused"
        docker unpause $TEMP_CONTAINER &>/dev/null
        set cont_status (_container_status $TEMP_CONTAINER)
    end
    if test "$cont_status" = "running"
        _log_info "Shutting the disposable VM down cleanly (disk is kept, not wiped)..."
        docker compose -p winapps-temp -f "$TEMP_COMPOSE_FILE" stop -t 120; or return 1
    end
    set -l img_id (docker inspect -f '{{.Image}}' $TEMP_CONTAINER 2>/dev/null)
    if test -z "$img_id"
        set img_id (docker compose -p winapps-temp -f "$TEMP_COMPOSE_FILE" config --images 2>/dev/null | head -n 1)
    end
    if test -z "$img_id"
        set img_id unknown
    end
    if test -e "$gdir/storage"
        docker run --rm -v "$gdir":/dst --entrypoint rm ghcr.io/dockur/windows:latest -rf /dst/storage &>/dev/null
    end
    mkdir -p "$gdir/storage"
    _log_info "Copying the disposable storage volume to $gdir/storage (reflink when possible)..."
    set -l t0 (date +%s)
    set -l copy_mode (_temp_golden_transfer "winapps-temp_data:/src:ro" "$gdir:/dst" /src /dst/storage)
    set -l copy_status $status
    set -l t1 (date +%s)
    if test $copy_status -ne 0
        _log_error "Golden copy failed (see output above). The disposable disk itself is untouched."
        return 1
    end
    # data.img is a raw image: qemu-img check does not apply (no internal
    # checksums). Verify it at least parses, sanity-check the size, and pin
    # the sha256 in meta.json; the restore boot test is the real proof.
    set -l img_format (qemu-img info --output=json "$gdir/storage/data.img" 2>/dev/null | python3 -c 'import json, sys; print(json.load(sys.stdin).get("format", ""))' 2>/dev/null)
    set -l img_bytes (stat -c %s "$gdir/storage/data.img")
    if test -z "$img_format"; or test $img_bytes -lt 1073741824
        _log_error "Image verification FAILED on $gdir/storage/data.img (format='$img_format', bytes=$img_bytes) — golden NOT recorded. The disposable disk itself is untouched."
        return 1
    end
    set -l check_result ok
    set -l sha (sha256sum "$gdir/storage/data.img" | awk '{print $1}')
    set -l storage_bytes (du -sb "$gdir/storage" | awk '{print $1}')
    set -l epoch (date +%s)
    set -l epoch_iso (date -Iseconds)
    set -l iso_name (basename "$TEMP_ISO_PATH")
    python3 -c '
import json, sys
meta = {
    "captured_at": int(sys.argv[1]),
    "captured_at_iso": sys.argv[2],
    "iso": sys.argv[3],
    "image": sys.argv[4],
    "data_img_sha256": sys.argv[5],
    "storage_bytes": int(sys.argv[6]),
    "copy_mode": sys.argv[7],
    "image_check": sys.argv[8],
    "image_format": sys.argv[10],
}
with open(sys.argv[9], "w") as fh:
    json.dump(meta, fh, indent=2)
' "$epoch" "$epoch_iso" "$iso_name" "$img_id" "$sha" "$storage_bytes" "$copy_mode" "$check_result" "$gdir/meta.json" "$img_format"; or return 1
    docker run --rm -v "$gdir":/dst --entrypoint chmod ghcr.io/dockur/windows:latest -R a-w /dst/storage &>/dev/null
    _log_success "Golden image captured in "(math $t1 - $t0)"s (copy mode: $copy_mode; format: $img_format, verified)."
    _log_info "Stored at $gdir — temp-up now restores it in seconds; temp-up --from-iso still reinstalls from ISO."
end

function temp_status
    docker ps -a --filter "name=$TEMP_CONTAINER"
    echo ""
    echo (set_color cyan)"Disposable VM disk volume (exists only while a session is installed):"(set_color normal)
    docker volume ls --filter "name=winapps-temp_data"
end

function temp_logs
    docker compose -p winapps-temp -f "$TEMP_COMPOSE_FILE" logs -f
end

function temp_web
    _log_info "Opening the disposable VM web console..."
    xdg-open "http://127.0.0.1:8007" &>/dev/null &
end

# 3. Container commands
function vm_up
    # Exclusive architecture: the disposable VM must be down before the
    # permanent one starts (and vice versa in temp_up).
    set -l temp_status (_container_status $TEMP_CONTAINER)
    if test "$temp_status" = "running"; or test "$temp_status" = "paused"
        _log_error "The disposable WinAppsTemp container is running (exclusive mode). Stop it first: ./setup.fish temp-down"
        return 1
    end
    check_secrets
    if not check_environment
        _log_error "Prerequisite check failed; startup aborted."
        return 1
    end
    ensure_offline_image

    # If the container was auto-paused by the idle timer, unpause instead of
    # trying to start it again.
    if test (docker inspect -f '{{.State.Status}}' WinApps 2>/dev/null) = "paused"
        _log_info "Container is paused; resuming (unpause)..."
        docker unpause WinApps &>/dev/null
        ensure_daemon
        _log_success "Container is active."
        return 0
    end

    _log_info "Starting the Windows VM container..."
    ensure_btrfs_nocow winapps_data winapps
    docker compose -f "$SCRIPT_DIR/compose.yml" up -d
    ensure_daemon
    _log_success "Container is active."
    echo ""
    echo "Web VNC console to watch the installation:"
    echo "   http://127.0.0.1:8006"
    echo ""
    echo "Windows username: "(get_secret USERNAME)" (password in $SECRETS_FILE)"
end

function vm_down
    _log_info "Stopping the Windows VM container..."
    if test (docker inspect -f '{{.State.Status}}' WinApps 2>/dev/null) = "paused"
        docker unpause WinApps &>/dev/null
    end
    docker compose -f "$SCRIPT_DIR/compose.yml" down -t 120
    stop_daemon
    _log_success "Container and daemon stopped."
end

function vm_pause
    _log_info "Freezing (pausing) the Windows VM container..."
    docker pause WinApps &>/dev/null
    _log_success "Container paused successfully."
end

function vm_unpause
    _log_info "Resuming (unpausing) the Windows VM container..."
    docker unpause WinApps &>/dev/null
    _log_success "Container is active."
end

function vm_clean_exit
    set -l target_action $argv[1] # "reboot" or "shutdown"
    set -l cont_status (docker inspect -f '{{.State.Status}}' WinApps 2>/dev/null)

    if test "$cont_status" = "paused"
        _log_info "Container is paused; unfreezing it..."
        docker unpause WinApps &>/dev/null
        set cont_status "running"
    end

    if test "$cont_status" = "running"
        _log_info "Gracefully stopping the container and flushing the Windows VM disk..."
        docker compose -f "$SCRIPT_DIR/compose.yml" stop -t 120
        stop_daemon
        _log_success "Container shut down successfully."
    end

    if test "$target_action" = "shutdown"
        _log_info "Performing a clean Omarchy shutdown..."
        omarchy system shutdown
    else
        _log_info "Performing a clean Omarchy reboot..."
        omarchy system reboot
    end
end

function vm_status
    docker ps -a --filter "name=WinApps"
    if test -f "$STATE_FILE"
        echo ""
        echo (set_color cyan)"Idle-daemon state:"(set_color normal)
        cat "$STATE_FILE"
        echo ""
    end
end

function vm_logs
    docker compose -f "$SCRIPT_DIR/compose.yml" logs -f
end

function vm_web
    _log_info "Opening the web VNC console..."
    xdg-open "http://127.0.0.1:8006" &>/dev/null &
end

function vm_rdp
    check_secrets
    set -l user (get_secret USERNAME)
    set -l pass (get_secret PASSWORD)

    # If the container is paused, unpause it first
    set -l cont_status (docker inspect -f '{{.State.Status}}' WinApps 2>/dev/null)
    if test "$cont_status" = "paused"
        _log_info "Container is paused; unfreezing it (unpause)..."
        docker unpause WinApps &>/dev/null
    else if test "$cont_status" != "running"
        _log_info "Container is off; starting it first..."
        vm_up; or return 1
    end

    _log_info "Waiting for the Windows RDP service to become ready..."
    notify-send -a "WinApps" -i "$ICON_FILE" "Windows Starting" "Waiting for RDP service to become ready..."

    set -l rdp_ready 0
    for i in (seq 1 60)
        # Check for a real RDP protocol response (TPKT + X.224 handshake)
        if python3 -c "
import socket
s = socket.socket()
s.settimeout(1.5)
try:
    s.connect(('127.0.0.1', 3389))
    s.send(bytes.fromhex('030000130ee000000000000100080003000000'))
    resp = s.recv(1024)
    if len(resp) >= 4 and resp[0] == 3:
        exit(0)
    exit(1)
except Exception:
    exit(1)
finally:
    s.close()
" &>/dev/null
            set rdp_ready 1
            break
        end
        sleep 2
    end

    if test $rdp_ready -eq 0
        _log_error "Timed out waiting for the RDP service to become ready."
        notify-send -a "WinApps" -u critical -i "$ICON_FILE" "Connection Failed" "Windows RDP service did not respond in time."
        return 1
    end

    # Short 1-second pause to stabilise the session
    sleep 1

    _log_info "Connecting via FreeRDP..."
    set -l rdp_bin
    if command -v xfreerdp3 &>/dev/null
        set rdp_bin xfreerdp3
    else if command -v xfreerdp &>/dev/null
        set rdp_bin xfreerdp
    else
        _log_error "freerdp not found!"
        return 1
    end

    # The RDP forward is loopback-only to our own VM, and Windows generates
    # a new self-signed certificate on every reinstall, so the certificate
    # is ignored entirely instead of kept in a known-hosts file that goes
    # stale (same as the disposable VM in temp_rdp).
    set -l rdp_args /v:127.0.0.1:3389 /u:"$user" /sec:nla /cert:ignore /dynamic-resolution /sound /microphone +clipboard
    mkdir -p "$LOG_DIR"
    if $rdp_bin /help 2>/dev/null | string match -q '*from-stdin*'
        # The password is passed via stdin so it never appears in ps output.
        printf '%s\n' "$pass" | nohup $rdp_bin $rdp_args /from-stdin:force >>"$LOG_DIR/xfreerdp.log" 2>&1 &
    else
        _log_warn "This FreeRDP build does not support /from-stdin; the password will be placed on the command line."
        nohup $rdp_bin $rdp_args /p:"$pass" >>"$LOG_DIR/xfreerdp.log" 2>&1 &
    end
    disown
    ensure_daemon
end

function temp_rdp
    check_secrets_temp
    set -l user (get_secret USERNAME $TEMP_SECRETS_FILE)
    set -l pass (get_secret PASSWORD $TEMP_SECRETS_FILE)

    set -l cont_status (_container_status $TEMP_CONTAINER)
    if test "$cont_status" = "paused"
        _log_info "Disposable container is paused; resuming (unpause)..."
        docker unpause $TEMP_CONTAINER &>/dev/null
    else if test "$cont_status" != "running"
        _log_info "Disposable VM is off; starting it (fresh)..."
        temp_up; or return 1
    end

    _log_info "Waiting for the disposable VM RDP service to become ready..."
    notify-send -a "WinAppsTemp" -i "$ICON_FILE" "Windows Temp Starting" "Waiting for RDP service to become ready..."

    set -l rdp_ready 0
    for i in (seq 1 60)
        if python3 -c "
import socket
s = socket.socket()
s.settimeout(1.5)
try:
    s.connect(('127.0.0.1', 3390))
    s.send(bytes.fromhex('030000130ee000000000000100080003000000'))
    resp = s.recv(1024)
    if len(resp) >= 4 and resp[0] == 3:
        exit(0)
    exit(1)
except Exception:
    exit(1)
finally:
    s.close()
" &>/dev/null
            set rdp_ready 1
            break
        end
        sleep 2
    end

    if test $rdp_ready -eq 0
        _log_error "Timed out waiting for the disposable VM RDP service to become ready."
        notify-send -a "WinAppsTemp" -u critical -i "$ICON_FILE" "Connection Failed" "Disposable Windows RDP service did not respond in time."
        return 1
    end

    sleep 1

    _log_info "Connecting to the disposable VM via FreeRDP..."
    set -l rdp_bin
    if command -v xfreerdp3 &>/dev/null
        set rdp_bin xfreerdp3
    else if command -v xfreerdp &>/dev/null
        set rdp_bin xfreerdp
    else
        _log_error "freerdp not found!"
        return 1
    end

    # Disposable VM gets a brand-new self-signed RDP certificate on every
    # reset, and the forward is loopback-only: ignore certificates here
    # (same as the permanent VM in vm_rdp).
    set -l rdp_args /v:127.0.0.1:3390 /u:"$user" /sec:nla /cert:ignore /dynamic-resolution /sound /microphone +clipboard
    mkdir -p "$LOG_DIR"
    if $rdp_bin /help 2>/dev/null | string match -q '*from-stdin*'
        printf '%s\n' "$pass" | nohup $rdp_bin $rdp_args /from-stdin:force >>"$LOG_DIR/xfreerdp-temp.log" 2>&1 &
    else
        _log_warn "This FreeRDP build does not support /from-stdin; the password will be placed on the command line."
        nohup $rdp_bin $rdp_args /p:"$pass" >>"$LOG_DIR/xfreerdp-temp.log" 2>&1 &
    end
    disown
end

# Idle control commands
function idle_cmd
    set -l cmd $argv[1]
    if not test -S "$CMD_SOCK"
        _log_warn "Daemon is not active. Restarting it..."
        ensure_daemon
        sleep 1
    end

    if test -S "$CMD_SOCK"
        python3 -c "
import socket, sys
try:
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(2.0)
    s.connect('$CMD_SOCK')
    s.sendall(b'$cmd\n')
    s.close()
    sys.exit(0)
except Exception:
    sys.exit(1)
" &>/dev/null
        if test $status -eq 0
            _log_success "Command '$cmd' sent to the daemon."
        else
            _log_error "Failed to send the command to the daemon."
        end
    else
        _log_error "Cannot communicate with the daemon."
    end
end

function idle_status
    if test -f "$STATE_FILE"
        python3 -c "
import json
with open('$STATE_FILE') as f:
    d = json.load(f)
state = d.get('state', 'unknown')
rem = d.get('remaining', 0)
win = d.get('active_windows', 0)
m, s = divmod(rem, 60)
print(f'Current state: {state}')
print(f'Open windows: {win}')
print(f'Time remaining before shutdown: {m} min and {s} sec')
"
    else
        _log_warn "No state file found (the container is off)."
    end
end

# Create desktop launchers (RDP and Web) and install icons
function install_launcher
    set -l dry_run 0
    if contains -- --dry-run $argv
        set dry_run 1
    end

    set -l apps_dir "$HOME/.local/share/applications"
    set -l icons_dir "$HOME/.local/share/icons/hicolor"

    # Icons are installed into the system theme; the .desktop files are managed by chezmoi
    # so there is a single source of truth.
    if test -f "$ICON_FILE"
        if test $dry_run -eq 1
            _log_info "[dry-run] Install icon to $icons_dir/48x48/apps/winapps.png"
        else
            mkdir -p "$icons_dir/48x48/apps" "$icons_dir/scalable/apps"
            cp -f "$ICON_FILE" "$icons_dir/48x48/apps/winapps.png"
            if test -f "$SCRIPT_DIR/winapps.svg"
                cp -f "$SCRIPT_DIR/winapps.svg" "$icons_dir/scalable/apps/winapps.svg"
            end
            gtk-update-icon-cache -f -t "$HOME/.local/share/icons/hicolor" 2>/dev/null
        end
    end

    if test $dry_run -eq 1
        _log_info "[dry-run] .desktop files are managed by chezmoi (winapps-rdp/web)."
        _log_info "[dry-run] Refresh desktop database in $apps_dir"
        return 0
    end

    update-desktop-database "$apps_dir" 2>/dev/null
    _log_success "Icons installed and desktop database refreshed."
end

# CLI entry point
set -l action $argv[1]

# Proxmox backend: delegate lifecycle commands to the Proxmox CLI handler.
# Local machine only needs FreeRDP, the idle daemon and the bar widget.
if _is_proxmox_backend
    switch "$action"
        case "init" "configure" "setup-env"
            check_secrets
            _log_success "Proxmox backend configured in $ENV_FILE (Windows credentials only; no local ISO paths needed)."
            exit 0
        case "check" "up" "start" "down" "stop" "stop-main" "pause" "unpause" "resume" \
             "reboot" "clean-reboot" "shutdown" "poweroff" "clean-shutdown" \
             "status" "logs" "web" "rdp" \
             "temp-up" "temp-start" "temp-down" "temp-stop" "temp-reset" "temp-recreate" \
             "temp-snapshot" "temp-status" "temp-logs" "temp-web" "temp-rdp"
            python3 "$SCRIPT_DIR/winapps_pve_cli.py" "$action" $argv[2..-1]
            exit $status
    end
end

switch "$action"
    case "init" "configure" "setup-env"
        init_env --force
    case "deps"
        install_deps
    case "check"
        check_environment
    case "up" "start"
        vm_up
    case "down" "stop"
        vm_down
    case "pause"
        vm_pause
    case "unpause" "resume"
        vm_unpause
    case "reboot" "clean-reboot"
        vm_clean_exit "reboot"
    case "shutdown" "poweroff" "clean-shutdown"
        vm_clean_exit "shutdown"
    case "status"
        vm_status
    case "logs"
        vm_logs
    case "web"
        vm_web
    case "rdp"
        vm_rdp
    case "temp-up" "temp-start"
        temp_up $argv[2..-1]
    case "temp-down" "temp-stop"
        temp_down
    case "temp-reset" "temp-recreate"
        temp_reset
    case "temp-snapshot"
        temp_snapshot $argv[2..-1]
    case "temp-status"
        temp_status
    case "temp-logs"
        temp_logs
    case "temp-web"
        temp_web
    case "temp-rdp"
        temp_rdp
    case "idle-status"
        idle_status
    case "idle-reset"
        idle_cmd "reset"
    case "idle-cancel"
        idle_cmd "cancel"
    case "daemon"
        ensure_daemon
    case "stop-daemon"
        stop_daemon
    case "install-launcher" "install-launchers"
        install_launcher $argv[2..-1]
    case "test"
        python3 -m unittest discover -s "$SCRIPT_DIR/tests" -v
    case "*"
        echo (set_color green)"===================================================="(set_color normal)
        echo (set_color cyan)"       Windows VM connection manager (FreeRDP) on Omarchy"(set_color normal)
        echo (set_color green)"===================================================="(set_color normal)
        echo "Commands:"
        echo "  ./setup.fish init               First-run setup: ask for ISO/Programs paths and create per-machine random secrets (.env and secrets stay outside the repo)"
        echo "  ./setup.fish deps               Install prerequisites and configure group access"
        echo "  ./setup.fish check              Full environment health check (Docker image, ISO, KVM, secrets)"
        echo "  ./setup.fish up                 Start/resume the container and enable monitoring"
        echo "  ./setup.fish down               Stop the container and the daemon"
        echo "  ./setup.fish pause              Freeze the container (instant resume)"
        echo "  ./setup.fish unpause            Resume a frozen container"
        echo "  ./setup.fish status             Container status and idle timer"
        echo "  ./setup.fish logs               View container logs"
        echo "  ./setup.fish web                Open the web console in the browser (http://localhost:8006)"
        echo "  ./setup.fish rdp                Connect directly to the full desktop via FreeRDP"
        echo "  ./setup.fish temp-up            Disposable VM (WinAppsTemp): restore the golden image when captured (seconds), else install fresh from the temp ISO (~6 min); --from-iso forces an ISO install"
        echo "  ./setup.fish temp-down          Stop the disposable VM and wipe its disk completely"
        echo "  ./setup.fish temp-reset         Same as temp-up (golden restore when available, else fresh ISO install)"
        echo "  ./setup.fish temp-snapshot      Save the current disposable disk as the golden image (cleanly stops the VM first; --force replaces an existing golden)"
        echo "  ./setup.fish temp-rdp           RDP connection to the disposable VM (port 3390)"
        echo "  ./setup.fish temp-web           Disposable VM web console (http://localhost:8007)"
        echo "  ./setup.fish temp-status        Disposable container and volume status"
        echo "  ./setup.fish temp-logs          Disposable VM logs"
        echo "  ./setup.fish idle-status        Show live idle-timer status"
        echo "  ./setup.fish idle-reset         Reset the idle timer (extend by 30 minutes)"
        echo "  ./setup.fish idle-cancel        Cancel auto-shutdown (run indefinitely)"
        echo "  ./setup.fish daemon             Enable the monitoring daemon service"
        echo "  ./setup.fish stop-daemon        Stop the monitoring daemon"
        echo "  ./setup.fish install-launchers  Install icons and refresh the desktop database"
        echo "  ./setup.fish test               Run the backend and daemon unit tests"
        echo ""
        echo "Backend: set WINAPPS_BACKEND=proxmox in .env to manage native Proxmox VMs (see README.md)."
end
