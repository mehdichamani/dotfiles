#!/usr/bin/env fish
# ==============================================================================
# WinApps Controller & Hyprland Socket2 Integration for Omarchy Linux
# ==============================================================================

set SCRIPT_DIR (path resolve (dirname (status filename)))
set SECRETS_FILE "$HOME/.ssh/secrets/winapps.env"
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

# تابع بارگذاری و اعتبارسنجی فایل .env محلی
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
    set -g PROGRAMS_DIR "$WINAPPS_PROGRAMS_DIR"
end

load_local_env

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

# 1. نصب پیش‌نیازها و تنظیم گروه‌ها
function install_deps
    _log_info "در حال بررسی و نصب بسته‌های پیش‌نیاز روی Omarchy/Arch..."
    sudo pacman -S --needed --noconfirm docker freerdp libnotify jq python

    _log_info "تنظیم دسترسی کاربر به گروه‌های docker و kvm..."
    sudo usermod -aG docker,kvm $USER
    sudo systemctl enable --now docker

    _log_success "پیش‌نیازها با موفقیت نصب و فعال شدند."
    _log_warn "اگر به تازگی به گروه‌ها اضافه شده‌اید، یک‌بار لاگ‌اوت و لاگین کنید."
end

# 2. بررسی و ایجاد سکرت‌ها
function check_secrets
    if not test -f "$SECRETS_FILE"
        _log_warn "فایل سکرت $SECRETS_FILE یافت نشد. در حال ساخت خودکار..."
        mkdir -p "$HOME/.ssh/secrets"
        set -l generated_pwd (python3 -c "import secrets, string; print(''.join(secrets.choice(string.ascii_letters + string.digits) for _ in range(8)))")
        printf "USERNAME=unreal\nPASSWORD=%s\n" $generated_pwd > "$SECRETS_FILE"
        chmod 600 "$SECRETS_FILE"
        _log_success "فایل سکرت با رمز ۸ رقمی تصادفی ساخته شد."
    end
end

function get_secret
    set -l key $argv[1]
    grep "^$key=" "$SECRETS_FILE" | cut -d'=' -f2-
end

# بررسی جامع سلامت سیستم و پیش‌نیازها (Health Check)
function check_environment
    echo (set_color cyan)"===================================================="(set_color normal)
    echo (set_color cyan)"       بررسی وضعیت و سلامت محیط WinApps             "(set_color normal)
    echo (set_color cyan)"===================================================="(set_color normal)
    set -l has_error 0

    # 1. بررسی پکیج‌های سیستمی
    echo ""
    echo (set_color yellow)"[۱/۷] بررسی پکیج‌ها و دستورات مورد نیاز:"(set_color normal)
    set -l required_cmds docker jq python3 notify-send
    for cmd in $required_cmds
        if type -q $cmd
            echo "  ✔ $cmd: "(set_color green)"یافت شد"(set_color normal)
        else
            echo "  ✘ $cmd: "(set_color red)"یافت نشد! لطفا ./setup.fish deps را اجرا کنید."(set_color normal)
            set has_error 1
        end
    end

    if type -q xfreerdp3
        echo "  ✔ FreeRDP (xfreerdp3): "(set_color green)"یافت شد"(set_color normal)
    else if type -q xfreerdp
        echo "  ✔ FreeRDP (xfreerdp): "(set_color green)"یافت شد"(set_color normal)
    else
        echo "  ✘ FreeRDP (xfreerdp/xfreerdp3): "(set_color red)"یافت نشد! لطفا ./setup.fish deps را اجرا کنید."(set_color normal)
        set has_error 1
    end

    # 2. بررسی دسترسی KVM
    echo ""
    echo (set_color yellow)"[۲/۷] بررسی شتاب‌دهنده سخت‌افزاری KVM:"(set_color normal)
    if test -c /dev/kvm
        if test -r /dev/kvm -a -w /dev/kvm
            echo "  ✔ /dev/kvm: "(set_color green)"موجود و قابل خواندن/نوشتن است"(set_color normal)
        else
            echo "  ⚠ /dev/kvm: "(set_color yellow)"موجود است اما دسترسی مستقیم کاربر وجود ندارد (عضویت در گروه kvm را چک کنید)"(set_color normal)
        end
    else
        echo "  ✘ /dev/kvm: "(set_color red)"یافت نشد! مجازی‌سازی در بایوس یا ماژول kvm فعال نیست."(set_color normal)
        set has_error 1
    end

    # 3. بررسی سرویس و دسترسی داکر
    echo ""
    echo (set_color yellow)"[۳/۷] بررسی سرویس داکر:"(set_color normal)
    if docker info &>/dev/null
        echo "  ✔ داکر: "(set_color green)"سرویس در حال اجراست و دسترسی مجاز است"(set_color normal)
    else
        echo "  ✘ داکر: "(set_color red)"امکان اتصال به daemon داکر نیست! (آیا سرویس فعال است و کاربر عضو گروه docker است؟)"(set_color normal)
        set has_error 1
    end

    # 4. بررسی ایمیج داکر
    echo ""
    echo (set_color yellow)"[۴/۷] بررسی ایمیج داکر (dockur/windows):"(set_color normal)
    if docker image inspect ghcr.io/dockur/windows:latest &>/dev/null
        echo "  ✔ ایمیج ghcr.io/dockur/windows:latest: "(set_color green)"موجود و آماده در Docker cache"(set_color normal)
    else
        echo "  ⚠ ایمیج داکر در کش یافت نشد. بررسی فایل پشتیبان آفلاین..."
        set -l tar_path "$PROGRAMS_DIR/docker-images/dockurr_windows_latest.tar"
        if test -f "$tar_path"
            echo "  ✔ فایل ایمیج آفلاین در هارد اکسترنال یافت شد: "(set_color green)"$tar_path"(set_color normal)
        else
            echo "  ✘ فایل ایمیج آفلاین در هارد اکسترنال نیز یافت نشد!"(set_color red)" ($tar_path)"(set_color normal)
            set has_error 1
        end
    end

    # 5. بررسی فایل .env محلی و متغیرهای مسیر
    echo ""
    echo (set_color yellow)"[۵/۷] بررسی فایل کانفیگ محیطی (.env):"(set_color normal)
    if test -f "$ENV_FILE"
        echo "  ✔ فایل .env: "(set_color green)"یافت شد ($ENV_FILE)"(set_color normal)
        load_local_env

        # بررسی وجود دو ردیف الزامی در .env
        if test -z "$WINAPPS_ISO_PATH"
            echo "  ✘ ردیف WINAPPS_ISO_PATH: "(set_color red)"در فایل .env تعریف نشده است!"(set_color normal)
            set has_error 1
        else
            echo "  ✔ WINAPPS_ISO_PATH: "(set_color green)"$WINAPPS_ISO_PATH"(set_color normal)
        end

        if test -z "$WINAPPS_PROGRAMS_DIR"
            echo "  ✘ ردیف WINAPPS_PROGRAMS_DIR: "(set_color red)"در فایل .env تعریف نشده است!"(set_color normal)
            set has_error 1
        else
            echo "  ✔ WINAPPS_PROGRAMS_DIR: "(set_color green)"$WINAPPS_PROGRAMS_DIR"(set_color normal)
        end
    else
        echo "  ✘ فایل .env: "(set_color red)"یافت نشد! ($ENV_FILE)"(set_color normal)
        echo "     لطفاً یک فایل .env در این مسیر بسازید و دو متغیر زیر را در آن مقداردهی کنید:"
        echo "     WINAPPS_ISO_PATH=/path/to/windows.iso"
        echo "     WINAPPS_PROGRAMS_DIR=/path/to/programs"
        set has_error 1
    end

    # 6. بررسی درستی مسیر فایل ISO و پوشه برنامه‌ها
    echo ""
    echo (set_color yellow)"[۶/۷] بررسی صحت مسیرهای فایل ISO و پوشه برنامه‌ها:"(set_color normal)
    if test -n "$ISO_PATH" -a -f "$ISO_PATH"
        set -l iso_size (numfmt --to=iec (stat -c %s "$ISO_PATH" 2>/dev/null) 2>/dev/null)
        test -z "$iso_size"; and set iso_size "موجود"
        echo "  ✔ فایل ISO: "(set_color green)"یافت شد ($iso_size) -> $ISO_PATH"(set_color normal)
    else
        echo "  ✘ فایل ISO: "(set_color red)"در مسیر $ISO_PATH یافت نشد!"(set_color normal)
        set has_error 1
    end

    if test -n "$PROGRAMS_DIR" -a -d "$PROGRAMS_DIR"
        echo "  ✔ پوشه برنامه‌ها: "(set_color green)"یافت شد -> $PROGRAMS_DIR"(set_color normal)
    else
        echo "  ✘ پوشه برنامه‌ها: "(set_color red)"در مسیر $PROGRAMS_DIR یافت نشد!"(set_color normal)
        set has_error 1
    end

    # 7. بررسی سکرت‌ها
    echo ""
    echo (set_color yellow)"[۷/۷] بررسی فایل سکرت و متغیرهای محلی:"(set_color normal)
    if test -f "$SECRETS_FILE"
        echo "  ✔ فایل سکرت: "(set_color green)"یافت شد ($SECRETS_FILE)"(set_color normal)
        set -l u (get_secret USERNAME)
        if test -n "$u"
            echo "     کاربر تعریف‌شده: "(set_color cyan)"$u"(set_color normal)
        end
    else
        echo "  ⚠ فایل سکرت وجود ندارد؛ هنگام اولین اجرای ./setup.fish up یا check خودکار ساخته می‌شود."
        check_secrets
    end

    echo ""
    echo (set_color cyan)"===================================================="(set_color normal)
    if test $has_error -eq 0
        _log_success "همه پیش‌نیازها و فایل‌ها با موفقیت تأیید شدند. سیستم آماده راه‌اندازی است!"
        return 0
    else
        _log_warn "برخی موارد نیاز به بررسی یا برطرف‌سازی دارند."
        return 1
    end
end

# بررسی و لود خودکار ایمیج آفلاین از هارد اکسترنال
function ensure_offline_image
    if not docker image inspect ghcr.io/dockur/windows:latest &>/dev/null
        set -l tar_path "$PROGRAMS_DIR/docker-images/dockurr_windows_latest.tar"
        if test -f "$tar_path"
            _log_info "ایمیج محلی در داکر یافت نشد. در حال بارگذاری سریع از هارد اکسترنال..."
            set -l loaded_out (docker load -i "$tar_path")
            set -l img_id (echo $loaded_out | grep -o 'sha256:[a-f0-9]*' | head -n 1)
            if test -n "$img_id"
                docker tag "$img_id" ghcr.io/dockur/windows:latest
                docker tag "$img_id" dockur/windows:latest
                _log_success "ایمیج آفلاین با موفقیت لود و برچسب‌گذاری شد."
            end
        end
    end
end

# مدیریت دیمن پایتونی مانیتورینگ
function ensure_daemon
    # Prefer the systemd user unit (restart on failure + journald logs).
    if test -f "$SYSTEMD_UNIT"
        systemctl --user daemon-reload &>/dev/null
        if systemctl --user enable --now winapps-idle.service &>/dev/null
            return 0
        end
        _log_warn "سرویس systemd دیمن فعال نشد؛ اجرای مستقیم به عنوان جایگزین."
    end

    if not pgrep -f "$DAEMON_SCRIPT" &>/dev/null
        _log_info "در حال اجرای دیمن مانیتورینگ رویدادمحور Hyprland..."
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

# 3. دستورات کانتینر
function vm_up
    check_secrets
    if not check_environment
        _log_error "بررسی پیش‌نیازها با خطا مواجه شد؛ راه‌اندازی متوقف شد."
        return 1
    end
    ensure_offline_image

    # If the container was auto-paused by the idle timer, unpause instead of
    # trying to start it again.
    if test (docker inspect -f '{{.State.Status}}' WinApps 2>/dev/null) = "paused"
        _log_info "کانتینر معلق است؛ در حال از سرگیری (unpause)..."
        docker unpause WinApps &>/dev/null
        ensure_daemon
        _log_success "کانتینر فعال شد."
        return 0
    end

    _log_info "در حال راه‌اندازی کانتینر Windows VM..."
    docker compose -f "$SCRIPT_DIR/compose.yml" up -d
    ensure_daemon
    _log_success "کانتینر فعال شد."
    echo ""
    echo "🌐 کنسول وب VNC جهت مشاهده و تکمیل نصب:"
    echo "   http://127.0.0.1:8006"
    echo ""
    echo "🔑 کاربر ویندوز: "(get_secret USERNAME)" (رمز در $SECRETS_FILE)"
end

function vm_down
    _log_info "در حال توقف کانتینر Windows VM..."
    if test (docker inspect -f '{{.State.Status}}' WinApps 2>/dev/null) = "paused"
        docker unpause WinApps &>/dev/null
    end
    docker compose -f "$SCRIPT_DIR/compose.yml" down -t 120
    stop_daemon
    _log_success "کانتینر و دیمن متوقف شدند."
end

function vm_pause
    _log_info "در حال فریز کردن (pause) کانتینر Windows VM..."
    docker pause WinApps &>/dev/null
    _log_success "کانتینر با موفقیت معلق شد."
end

function vm_unpause
    _log_info "در حال از سرگیری (unpause) کانتینر Windows VM..."
    docker unpause WinApps &>/dev/null
    _log_success "کانتینر فعال شد."
end

function vm_clean_exit
    set -l target_action $argv[1] # "reboot" or "shutdown"
    set -l cont_status (docker inspect -f '{{.State.Status}}' WinApps 2>/dev/null)

    if test "$cont_status" = "paused"
        _log_info "کانتینر معلق است، در حال خارج کردن از فریز..."
        docker unpause WinApps &>/dev/null
        set cont_status "running"
    end

    if test "$cont_status" = "running"
        _log_info "در حال توقف منظم کانتینر و ذخیره ایمن دیسک Windows VM..."
        docker compose -f "$SCRIPT_DIR/compose.yml" stop -t 120
        stop_daemon
        _log_success "کانتینر با موفقیت خاموش شد."
    end

    if test "$target_action" = "shutdown"
        _log_info "در حال اجرای خاموشی تمیز Omarchy..."
        omarchy system shutdown
    else
        _log_info "در حال اجرای راه‌اندازی مجدد تمیز Omarchy..."
        omarchy system reboot
    end
end

function vm_status
    docker ps -a --filter "name=WinApps"
    if test -f "$STATE_FILE"
        echo ""
        echo (set_color cyan)"وضعیت سیستم Idle:"(set_color normal)
        cat "$STATE_FILE"
        echo ""
    end
end

function vm_logs
    docker compose -f "$SCRIPT_DIR/compose.yml" logs -f
end

function vm_web
    _log_info "در حال باز کردن کنسول وب VNC..."
    xdg-open "http://127.0.0.1:8006" &>/dev/null &
end

function vm_rdp
    check_secrets
    set -l user (get_secret USERNAME)
    set -l pass (get_secret PASSWORD)

    # اگر کانتینر در حالت pause است، ابتدا unpause می‌کنیم
    set -l cont_status (docker inspect -f '{{.State.Status}}' WinApps 2>/dev/null)
    if test "$cont_status" = "paused"
        _log_info "کانتینر معلق (paused) است، در حال خارج کردن از فریز (unpause)..."
        docker unpause WinApps &>/dev/null
    else if test "$cont_status" != "running"
        _log_info "کانتینر خاموش است، ابتدا در حال روشن کردن..."
        vm_up; or return 1
    end

    _log_info "در حال انتظار برای آماده شدن سرویس RDP ویندوز..."
    notify-send -a "WinApps" -i "$ICON_FILE" "Windows Starting" "Waiting for RDP service to become ready..."

    set -l rdp_ready 0
    for i in (seq 1 60)
        # بررسی پاسخ واقعی پروتکل RDP (هندشیک TPKT + X.224)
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
        _log_error "مهلت انتظار برای آماده‌سازی RDP به پایان رسید."
        notify-send -a "WinApps" -u critical -i "$ICON_FILE" "Connection Failed" "Windows RDP service did not respond in time."
        return 1
    end

    # وقفه کوتاه ۱ ثانیه‌ای جهت تثبیت نشست
    sleep 1

    _log_info "در حال اتصال RDP با FreeRDP..."
    set -l rdp_bin
    if command -v xfreerdp3 &>/dev/null
        set rdp_bin xfreerdp3
    else if command -v xfreerdp &>/dev/null
        set rdp_bin xfreerdp
    else
        _log_error "نرم‌افزار freerdp پیدا نشد!"
        return 1
    end

    set -l rdp_args /v:127.0.0.1:3389 /u:"$user" /sec:nla /cert:tofu /dynamic-resolution /sound /microphone +clipboard
    mkdir -p "$LOG_DIR"
    if $rdp_bin /help 2>/dev/null | string match -q '*from-stdin*'
        # رمز از طریق stdin پاس می‌شود تا در خروجی ps دیده نشود.
        printf '%s\n' "$pass" | nohup $rdp_bin $rdp_args /from-stdin:force >>"$LOG_DIR/xfreerdp.log" 2>&1 &
    else
        _log_warn "این نسخه FreeRDP از /from-stdin پشتیبانی نمی‌کند؛ رمز روی خط فرمان قرار می‌گیرد."
        nohup $rdp_bin $rdp_args /p:"$pass" >>"$LOG_DIR/xfreerdp.log" 2>&1 &
    end
    disown
    ensure_daemon
end

# دستورات کنترلی Idle
function idle_cmd
    set -l cmd $argv[1]
    if not test -S "$CMD_SOCK"
        _log_warn "دیمن فعال نیست. در حال اجرای مجدد..."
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
            _log_success "دستور '$cmd' به دیمن ارسال شد."
        else
            _log_error "خطا در ارسال دستور به دیمن."
        end
    else
        _log_error "امکان برقراری ارتباط با دیمن وجود ندارد."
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
print(f'وضعیت فعلی: {state}')
print(f'پنجره‌های باز: {win}')
print(f'زمان باقیمانده تا خاموشی: {m} دقیقه و {s} ثانیه')
"
    else
        _log_warn "فایل وضعیتی یافت نشد (کانتینر خاموش است)."
    end
end

# ساخت لانچرهای دسکتاپ (RDP و Web) و نصب آیکون‌ها
function install_launcher
    set -l dry_run 0
    if contains -- --dry-run $argv
        set dry_run 1
    end

    set -l apps_dir "$HOME/.local/share/applications"
    set -l icons_dir "$HOME/.local/share/icons/hicolor"

    # آیکون‌ها در تم سیستم نصب می‌شوند؛ خود فایل‌های .desktop توسط chezmoi
    # مدیریت می‌شوند تا منبع حقیقت یکی باشد.
    if test -f "$ICON_FILE"
        if test $dry_run -eq 1
            _log_info "[dry-run] نصب آیکون در $icons_dir/48x48/apps/winapps.png"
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
        _log_info "[dry-run] فایل‌های .desktop با chezmoi مدیریت می‌شوند (winapps-rdp/web)."
        _log_info "[dry-run] به‌روزرسانی دیتابیس دسکتاپ در $apps_dir"
        return 0
    end

    update-desktop-database "$apps_dir" 2>/dev/null
    _log_success "آیکون‌ها نصب و دیتابیس دسکتاپ به‌روزرسانی شد."
end

# منوی کاربری
set -l action $argv[1]

switch "$action"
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
        echo (set_color cyan)"       مدیریت اتصال Windows VM (FreeRDP) در Omarchy"(set_color normal)
        echo (set_color green)"===================================================="(set_color normal)
        echo "فرامین اجرایی:"
        echo "  ./setup.fish deps               نصب پیش‌نیازها و تنظیم دسترسی گروه‌ها"
        echo "  ./setup.fish check              بررسی جامع سلامت محیط (ایمیج داکر، ISO، KVM، سکرت‌ها)"
        echo "  ./setup.fish up                 روشن/از سرگیری کانتینر و فعال‌سازی مانیتورینگ"
        echo "  ./setup.fish down               خاموش کردن کانتینر و متوقف کردن دیمن"
        echo "  ./setup.fish pause              فریز کردن کانتینر (resume فوری)"
        echo "  ./setup.fish unpause            از سرگیری کانتینر فریز شده"
        echo "  ./setup.fish status             وضعیت کانتینر و تایمر Idle"
        echo "  ./setup.fish logs               مشاهده لاگ کانتینر"
        echo "  ./setup.fish web                باز کردن کنسول تحت وب در مرورگر (http://localhost:8006)"
        echo "  ./setup.fish rdp                اتصال مستقیم به محیط کامل دسکتاپ با FreeRDP"
        echo "  ./setup.fish idle-status        مشاهده وضعیت زنده زمان و تایمر خاموشی"
        echo "  ./setup.fish idle-reset         ریست کردن تایمر خاموشی (تمدید ۳۰ دقیقه)"
        echo "  ./setup.fish idle-cancel        لغو خاموشی خودکار (روشن ماندن دائم)"
        echo "  ./setup.fish daemon             فعال‌سازی سرویس/دیمن مانیتورینگ"
        echo "  ./setup.fish stop-daemon        توقف دیمن مانیتورینگ"
        echo "  ./setup.fish install-launchers  نصب آیکون‌ها و به‌روزرسانی دیتابیس دسکتاپ"
        echo "  ./setup.fish test               اجرای تست‌های واحد دیمن"
        echo ""
end
