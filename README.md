<div>
  <a href="#english" style="text-decoration:none;margin-right:8px;padding:8px 14px;border:1px solid #0366d6;border-radius:6px;color:#0366d6;font-weight:600;">English</a>
  <a href="#persian" style="text-decoration:none;padding:8px 14px;border:1px solid #0366d6;border-radius:6px;color:#0366d6;font-weight:600;">فارسی</a>
</div>

---

<a id="english"></a>

# Cross-Platform P2P Dotfiles & System Workspace

A cross-platform configuration ecosystem managed with **[chezmoi](https://www.chezmoi.io/)**, synchronized peer-to-peer (P2P) across Arch/Omarchy Linux, Windows (PowerShell), and Android (Termux).

---

## 🌟 Highlights & Key Custom Tools

This repository goes beyond basic configuration files—it includes an integrated suite of automation scripts and intelligent networking utilities designed for seamless multi-device workflows:

### 1. 🔄 `cm` — Unified Chezmoi & P2P Mesh Manager
A cross-platform dotfiles CLI implemented in native **Fish shell** (`dot_config/fish/functions/cm.fish`) and **PowerShell** (`Documents/PowerShell/Functions/cm.ps1`).

- **Decentralized P2P Mesh:** Synchronizes dotfiles directly between active peers (`home`, `work`, `s24`, and newly added devices) without relying on a central git host.
- **Dynamic Peer Discovery:** Reads hosts, repo paths (`# @repo`), and targets dynamically from `~/.ssh/config`—no hardcoded IP addresses or device lists.
- **Ultra-Fast Network Probing:** Tests LAN and WAN connectivity in parallel using high-speed socket probes to select the lowest-latency route.
- **Proxy-Isolated Operations:** Automatically bypasses active system/shell proxies for local subnet operations to ensure ultra-fast peer transfers.
- **Standard Subcommands:**
  ```bash
  cm sync              # Sync bidirectionally with all reachable peers
  cm sync work         # Sync specifically with peer 'work'
  cm apply             # Apply changes to live system
  cm apply deep        # Apply changes and auto-reload desktop (Hyprland & Bar)
  cm patch status      # Check system patch status (e.g. splash branding)
  cm diff / cm status  # Direct chezmoi diff/status inspection
  ```

### 2. ⚡ `s` — Smart SSH Connection Router & Tunnel Manager
A contextual SSH wrapper and remote execution tool available in **Fish** and **PowerShell**.

- **Dynamic Priority & Fallback:** Evaluates connection routes defined in `~/.ssh/config` (`# @priority`) to seamlessly route traffic via LAN, Tailscale, or WAN/Cloudflare.
- **Remote Desktop Tunneling:**
  ```bash
  s -rdp work          # Creates an encrypted tunnel (3390 -> 3389) and launches FreeRDP
  s -vnc home          # Creates an encrypted tunnel (5901 -> 5900) and launches TigerVNC
  ```
- **Cross-Platform Shell Packaging:** Detects target platform shell metadata (`# @shell fish|pwsh|bash`) and packages commands accordingly:
  ```bash
  s work 'Get-Process'        # Dispatches correctly into PowerShell
  s home 'hyprctl monitors'   # Dispatches correctly into Fish/Linux environment
  ```
- **Interactive Autocompletion:** Autocompletes group and peer names directly in the shell.

### 3. 🌐 `proxy` / `withproxy` / `noproxy` — Unified Proxy Management Suite
A comprehensive proxy controller (`dot_config/scripts/px.sh`) supporting CLI, desktop GUI environments, and system services.

- **Two Scopes (Quick / Deep):**
  - **Quick (default, no sudo):** `px 3067` — CLI (Shell/NPM/Git) + GUI (GSettings when available)
  - **Deep (all):** `px --all 3067` (also `--deep` / `-d` / `-a`) — adds systemd/Docker daemon + Docker client + APT (needs sudo)
- **Termux / Android aware:** GUI (GSettings) and systemd/Docker layers are reported as *skipped* instead of failing; root-only APT writes degrade gracefully when `sudo`/`tsu` are missing. `px --deep` configures Termux `pkg`/APT through `$PREFIX/etc/apt/apt.conf.d/99proxy` without root.
- **One-Shot Execution Wrappers:**
  - `withproxy <cmd>`: Runs a single command with proxy environment variables injected (falls back to configured presets without altering your active shell).
  - `noproxy <cmd>`: Executes a command with all proxy environment variables stripped.
- **State Persistence & TUI:**
  - Preserves persistent proxy state in `~/.config/proxy_state`.
  - Running `proxy` without arguments launches an interactive terminal menu.

### 4. 🖥️ `oc` — OpenCode Server (tmux)
Runs a password-protected OpenCode web server in a detached tmux session, identically on Omarchy and Termux.

- **Commands:** `oc start | stop | restart | status | open | logs | password`
- **Proxy:** follows the shell environment set by `proxy`/`px`; run `oc restart` after changing the proxy.
- **Password:** read from `~/.ssh/secrets/opencode.env` (mode 600); `oc` never creates or prints it automatically.
- **Desktop:** `SUPER + A` starts the server (if needed) and opens the local web UI.
- **No systemd, no IP/TUN detection, no Termux widget.** One implementation for both devices.

### 5. 🪟 `win-exec` + `win-ssh-temp` + `win-sshd-install` — Windows Access over LAN
Two single-file PowerShell scripts for any Windows 10/11 box, no install and no service:

- **`win-exec.ps1`** - token-authenticated TCP listener that runs each request in a child
  PowerShell. For the first minute and small work (logs, queries, registry). Random 8-digit token,
  one client at a time, `-Life` for auto-stop and `-Idle` to drop a silent client.
- **`win-ssh-temp.ps1`** - turns the same box into a **temporary OpenSSH server** on port 2233:
  writes the session public key (the repo key by default, fingerprint-pinned; a one-shot key via
  `-PubKey` also works) into the logged-in user's `.ssh\authorized_keys` - the same model as the
  permanent installer, never `administrators_authorized_keys` - opens the port for the
  any source by default (`-RemoteAddress LocalSubnet` restricts it on a trusted LAN; key-only auth
  is the boundary), switches the default shell to PowerShell, and after `-LifeMinutes` restores
  everything (key, firewall rule, shell, extracted binaries). Uses the portable
  `OpenSSH-Win64.zip` on machines without a built-in `sshd.exe` (tiny11 and friends).
- **`win-sshd-install.ps1`** - the permanent counterpart for a fresh box you cannot reach yet: one short
  `irm … | iex` line (self-elevating through UAC) installs `Microsoft.OpenSSH.Preview` 10.4 via
  winget or a local MSI (`-OpenSshMsiPath`, post-quantum ML-KEM key exchange), the latest PowerShell 7 LTS
  (or a local MSI via `-PwshMsiPath`) as the SSH default shell, the
  `sshd` service on Automatic and a Private-profile firewall rule. It downloads `win-sshd-install.pub`
  from this repo, verifies the fingerprint pinned in the script, and installs the key into the
  logged-in user's `.ssh\authorized_keys` - nobody types or pastes a key. A literal key can be passed
  with `-PubKey "<key line>"`, `-PubKeyFile` takes a local file. Password fallback stays
  on as recovery; `-NoPassword` closes it. Temp and permanent never run at the same time.

> Measured on a clean Windows VM: `scp` of a 128 MiB file in **1.4 s (91 MB/s up, 102 MB/s down)**
> versus 1-5 MB/s over the base64 channel. The timer closed the port, removed the rule and wiped the
> key by itself.

Both survive a half-finished run: firewall rules carry a group name (`win-exec`, `wa-ssh`) and are
purged on the next start, so a crashed run never leaves a rule behind.

📖 **[Quick-connect guide → https://mehdichamani.github.io/dotfiles/](https://mehdichamani.github.io/dotfiles/)**

🤖 **[Agent skill (SKILL.md) →](./dot_agents/skills/win-remote/SKILL.md)** - the full flow: shell, `scp`, cleanup.

---

## 💻 Environment & Architecture

| Platform | Role | Key Stack & Configs |
| :--- | :--- | :--- |
| **Linux (`home`)** | Primary Desktop | Omarchy Linux (Arch-based), Hyprland (`dot_config/hypr/`), WezTerm, Fish shell, Starship, `mise` |
| **Windows (`work`)** | Secondary Workstation | PowerShell 7+ (`Documents/PowerShell/`), Windows Terminal, OpenSSH |
| **Android (`s24`)** | Mobile Environment | Termux, Fish shell, customized micro-utilities |

### Additional Projects in Repository
- **[cf-ssh-sync](./projects/cf-ssh-sync/README.md):** Zero-Knowledge AES-256 encrypted SSH key sync service using Cloudflare Workers and a cross-platform client (Linux, Android, Windows, macOS).
- **[Jellyfin Media Server](./projects/jellyfin/README.md):** Dockerized home media server setup with host proxy routing for metadata and posters.
- **[WinApps Docker VM](./projects/winapps/README.md):** Docker-based Windows VM environment with automated FreeRDP desktop integration.

---

## 🚀 Getting Started

### 1. Installation
Install `chezmoi` on your platform:
```bash
# Arch Linux
sudo pacman -S chezmoi

# Other Linux / macOS
sh -c "$(curl -fsLS get.chezmoi.io)"

# Windows (winget)
winget install chezmoi.chezmoi
```

### 2. Initialization & Application
Clone and apply the configuration to your environment:
```bash
chezmoi init mehdichamani/dotfiles
chezmoi diff
chezmoi apply
```

---

<a id="persian"></a>

# فارسی

<div dir="rtl" align="right">

# دات‌فایل‌ها و محیط کاری توزیع‌شده P2P (Cross-Platform)

یک اکوسیستم جامع و کراس‌پلتفرم برای مدیریت و همگام‌سازی فایل‌های پیکربندی با استفاده از **[chezmoi](https://www.chezmoi.io/)**، به صورت نظیر‌به‌نظیر (P2P) میان سیستم‌های لینوکس (Arch/Omarchy)، ویندوز (PowerShell) و اندروید (Termux).

---

## 🌟 ابزارها و اسکریپت‌های اختصاصی

این مخزن فراتر از فایل‌های متنی ساده است؛ مجموعه‌ای از اسکریپت‌های کاربردی و هوشمند برای مدیریت شبکه، همگام‌سازی خودکار و پروکسی در آن تعبیه شده است:

### ۱. 🔄 ابزار `cm` — مدیریت یکپارچه دات‌فایلز و همگام‌سازی نظیر‌به‌نظیر (P2P Mesh)
موتور استاندارد مدیریت دات‌فایل‌ها و همگام‌سازی که در هر دو شل **Fish** (`dot_config/fish/functions/cm.fish`) و **PowerShell** (`Documents/PowerShell/Functions/cm.ps1`) پیاده‌سازی شده است.

- **شبکه نامتمرکز (P2P Mesh):** همگام‌سازی مستقیم مخزن Chezmoi بین دستگاه‌ها (`home`, `work`, `s24`) بدون نیاز به سرور مرکزی یا Push به ریپوی عمومی گیت‌هاب در هر تغییر کوچک.
- **کشف پویای دستگاه‌ها (Dynamic Discovery):** استخراج خودکار آدرس‌ها، نام پیرها و مسیر مخزن (`# @repo`) از متادیتای فایل `~/.ssh/config` بدون وابستگی به IPهای ثابت.
- **پروب سریع شبکه:** پایش هم‌زمان وضعیت شبکه LAN و اینترنت از طریق سوکت پروب فوق‌سریع برای انتخاب کم‌تاخیرترین مسیر ارتباطی.
- **ایزولاسیون پروکسی:** دور زدن خودکار پروکسی‌های فعال برای ارتباطات شبکه محلی (LAN) جهت تضمین نهایت سرعت در همگام‌سازی.
- **زیرفرمان‌های استاندارد:**
  ```bash
  cm sync              # همگام‌سازی دوطرفه با تمام دستگاه‌های آنلاین در دسترس
  cm sync work         # همگام‌سازی اختصاصی با دستگاه work
  cm apply             # اعمال دات‌فایل‌ها به سیستم
  cm apply deep        # اعمال دات‌فایل‌ها و ری‌استارت خودکار دسکتاپ (Hyprland & Bar)
  cm patch status      # بررسی وضعیت پچ‌های سیستمی (مانند splash branding)
  cm diff / cm status  # بررسی مستقیم وضعیت و تغییرات با chezmoi
  ```

### ۲. ⚡ اسکریپت `s` — مسیریاب هوشمند SSH و مدیریت تونل‌ها
ابزار مدیریت اتصال، تونل‌زدن و اجرای فرامین راه دور در **Fish** و **PowerShell**.

- **انتخاب هوشمند مسیر (Fallback):** بررسی اولویت‌های اتصال (`# @priority`) در `~/.ssh/config` و جابه‌جایی خودکار بین شبکه محلی (LAN)، تیل‌اسکیل یا اینترنت.
- **تونل‌سازی و اتصال دسکتاپ از راه دور (RDP & VNC):**
  ```bash
  s -rdp work          # برقراری تونل امن (3390 -> 3389) و باز کردن خودکار کلاینت FreeRDP
  s -vnc home          # برقراری تونل امن (5901 -> 5900) و اتصال TigerVNC
  ```
- **اجرای متناسب فرامین در شل مقصد:** شناسایی شل نیتیو مقصد بر اساس تگ `# @shell` در تنظیمات SSH:
  ```bash
  s work 'Get-Service'        # اجرای خودکار دستور درون PowerShell ویندوز
  s home 'hyprctl monitors'   # اجرای خودکار دستور درون محیط لینوکس/فیش
  ```
- **پشتیبانی کامل از Autocomplete:** تکمیل خودکار نام گروه‌ها و میزبان‌ها در خط فرمان.

### ۳. 🌐 مدیریت جامع پروکسی (`proxy` / `withproxy` / `noproxy`)
مدیریت یکپارچه وضعیت پروکسی در شل، رابط گرافیکی دسکتاپ و سرویس‌های سیستمی (`dot_config/scripts/px.sh`).

- **دو حالت Quick / Deep:**
  - **Quick (پیش‌فرض، بدون sudo):** `px 3067` — CLI (Shell/NPM/Git) + GUI (GSettings در صورت وجود)
  - **Deep (همه‌چیز):** `px --all 3067` (یا `--deep` / `-d` / `-a`) — به‌همراه systemd/Docker daemon و Docker client و APT (نیازمند sudo)
- **سازگار با Termux / اندروید:** لایه‌های GUI (GSettings) و systemd/Docker به‌جای خطا با برچسب *skipped* گزارش می‌شوند و نوشتن‌های روت‌محور APT در نبود `sudo`/`tsu` بی‌خطا رد می‌شوند. `px --deep` روی Termux پروکسی `pkg`/APT را بدون روت از طریق `$PREFIX/etc/apt/apt.conf.d/99proxy` تنظیم می‌کند.
- **اجرای موقت و تفکیک‌شده فرامین:**
  - `withproxy <command>`: اجرای یک دستور خاص با اعمال متغیرهای پروکسی (بدون تغییر در محیط فعال ترمینال).
  - `noproxy <command>`: اجرای یک دستور خاص با حذف تمامی متغیرهای پروکسی.
- **منوی تعاملی و ذخیره وضعیت:**
  - ذخیره وضعیت پایدار در `~/.config/proxy_state`.
  - اجرای دستور `proxy` به تنهایی، منوی متنی تعاملی (TUI) را در اختیارتان می‌گذارد.

### ۴. 🖥️ دستور `oc` — سرور OpenCode (tmux)
اجرای سرور وب OpenCode همراه با پسورد در یک نشست tmux جدا، به‌صورت یکسان روی Omarchy و Termux.

- **دستورات:** `oc start | stop | restart | status | open | logs | password`
- **پروکسی:** از محیط شلی که `proxy`/`px` تنظیم کرده تبعیت می‌کند؛ بعد از تغییر پروکسی `oc restart` بزنید.
- **پسورد:** از `~/.ssh/secrets/opencode.env` (mode 600) خوانده می‌شود؛ `oc` خودش نمی‌سازد و چاپ نمی‌کند.
- **دسکتاپ:** `SUPER + A` سرور را (در صورت نیاز) بالا می‌آورد و رابط وب لوکال را باز می‌کند.
- **بدون systemd، بدون تشخیص IP/TUN و بدون ویجت Termux.** یک پیاده‌سازی برای هر دو دستگاه.

### ۵. 🪟 `win-exec` + `win-ssh-temp` + `win-sshd-install` — دسترسی ویندوز روی شبکه محلی
دو اسکریپت تک‌فایلی PowerShell برای هر ویندوز ۱۰/۱۱، بدون نصب و بدون سرویس:

- **`win-exec.ps1`** — لیسنر TCP که هر درخواست را به‌صورت یک PowerShell فرزند اجرا می‌کند.
  برای اولین دقیقه و کارهای سبک (لاگ، کوئری، رجیستری). توکن ۸ رقمی تصادفی، یک کلاینت هم‌زمان،
  `-Life` برای خاموش‌شدن خودکار و `-Idle` برای رهاکردن کلاینت ساکت.
- **`win-ssh-temp.ps1`** — همان کانال را به یک **OpenSSH موقت** روی پورت ۲۲۳۳ تبدیل می‌کند: کلید عمومی
  سشن (به‌صورت پیش‌فرض کلید ریپو با فینگرپرینت پین‌شده؛ کلید یک‌بارمصرف با `-PubKey` هم کار می‌کند) را در
  `.ssh\authorized_keys` کاربرِ لاگین‌شده می‌نویسد — همان مدل نصب‌کنندهٔ دائمی، هرگز
  `administrators_authorized_keys` — پورت را به‌صورت پیش‌فرض برای هر سورسی باز می‌کند
  (با `-RemoteAddress LocalSubnet` روی LAN مورداعتماد محدود می‌شود)، `sshd` را
  بالا می‌آورد و بعد از `-LifeMinutes` همه‌چیز را برمی‌گرداند (کلید، رول فایروال، پوشهٔ باینری‌ها،
  پوستهٔ پیش‌فرض). روی ویندوزهای بدون OpenSSH از باینری پرتابل `OpenSSH-Win64.zip` استفاده می‌کند.
- **`win-sshd-install.ps1`** — نسخهٔ دائمی برای ویندوز تازه‌ای که هنوز هیچ دسترسی‌ای به آن نداری: یک خط
  کوتاه `irm … | iex` (با خودارتقایی از طریق UAC)، ‏`Microsoft.OpenSSH.Preview` نسخهٔ ۱۰٫۴ را با
  winget یا MSI محلی (`-OpenSshMsiPath`) نصب می‌کند (تبادل کلید Post-Quantum از نوع ML-KEM)، آخرین
  نسخهٔ LTS پاورشل ۷ (یا MSI محلی با `-PwshMsiPath`) را پوستهٔ پیش‌فرض
  SSH می‌کند، سرویس `sshd` را روی Automatic و رول فایروال Private می‌سازد. فایل `win-sshd-install.pub` را
  از همین ریپو دانلود، با فینگرپرینت پین‌شده داخل اسکریپت راستی‌آزمایی و در `.ssh\authorized_keys`
  کاربرِ لاگین‌شده نصب می‌کند — هیچ‌کس کلید تایپ یا پیست نمی‌کند. کلید متنی مستقیم با
  `-PubKey "<key line>"` و فایل محلی با `-PubKeyFile` هم پشتیبانی می‌شود. فالبک پسورد برای ریکاوری روشن
  می‌ماند و با `-NoPassword` بسته می‌شود. حالت موقت و دائمی هم‌زمان اجرا نمی‌شوند.

> در تست واقعی روی یک ویندوز تمیز: `scp` یک فایل ۱۲۸MiB در **۱٫۴ ثانیه (۹۱MB/s آپلود، ۱۰۲MB/s دانلود)**
> در برابر ۱–۵ MB/s کانال base64. سرور بعد از تایمر خودش پورت را بست، رول را حذف کرد و کلید را پاک کرد.

هر دو در برابر اجرای نیمه‌کاره مقاوم‌اند: رول‌های فایروال با نام گروه (`win-exec`, `wa-ssh`)
شماره‌گذاری می‌شوند و در شروع بعدی پاک می‌شوند، پس اجرای کرش‌شده رول لو رفته باقی نمی‌گذارد.

📖 **[راهنمای اتصال سریع ← https://mehdichamani.github.io/dotfiles/](https://mehdichamani.github.io/dotfiles/)**

🤖 **[مهارت عامل (SKILL.md)](./dot_agents/skills/win-remote/SKILL.md)** — روند کامل: از گرفتن شل تا `scp` و پاک‌سازی.

---

## 💻 مشخصات محیط و معماری

| پلتفرم | نقش در شبکه | پیکربندی و ابزارهای اصلی |
| :--- | :--- | :--- |
| **لینوکس (`home`)** | سیستم دسکتاپ اصلی | Omarchy Linux بر پایه Arch، مدیر پنجره Hyprland (`dot_config/hypr/`)، ترمینال WezTerm، شل Fish، Starship، `mise` |
| **ویندوز (`work`)** | ورک‌استیشن اداری | PowerShell 7+ (`Documents/PowerShell/`)، ویندوز ترمینال، سرویس OpenSSH |
| **اندروید (`s24`)** | پایانه همراه | محیط Termux، شل Fish، اسکریپت‌ها و ابزارهای بهینه‌شده |

### پروژه‌ها و مستندات دیگر در این مخزن
- **[پروژه cf-ssh-sync](./projects/cf-ssh-sync/README.md):** همگام‌سازی امن و سرتاسر رمزنگاری‌شده (Zero-Knowledge AES-256) کلیدهای SSH با استفاده از Cloudflare Workers در لینوکس، ویندوز، مک و اندروید.
- **[سرور چندرسانه‌ای Jellyfin](./projects/jellyfin/README.md):** راه‌اندازی کانتینر Jellyfin به همراه راهنمای هدایت ترافیک متادیتا و پوسترها از پروکسی میزبان.
- **[ماشین مجازی ویندوز WinApps](./projects/winapps/README.md):** محیط کانتینری ویندوز در داکر به همراه یکپارچگی لانچر ریموت دسکتاپ (FreeRDP) در لینوکس.

---

## 🚀 راه‌اندازی و استفاده

۱. نصب `chezmoi` بر روی سیستم مورد نظر:
```bash
# آرچ لینوکس
sudo pacman -S chezmoi

# سایر توزیع‌های لینوکس
sh -c "$(curl -fsLS get.chezmoi.io)"

# ویندوز
winget install chezmoi.chezmoi
```

۲. دریافت و پیاده‌سازی پیکربندی:
```bash
chezmoi init mehdichamani/dotfiles
chezmoi diff
chezmoi apply
```

</div>

