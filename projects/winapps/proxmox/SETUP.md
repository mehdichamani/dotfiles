# راه‌اندازی WinApps روی Proxmox از صفر

پیش‌نیاز: فایل‌های ISO ویندوز، ISO درایور VirtIO و `OpenSSH-Win64.zip` روی Omarchy؛ Proxmox VE با IP ثابت و پل `vmbr0`، استوریج‌های `local-lvm` و `local` و ورود SSH با کاربر `root` و کلید.

## ۱. پیکربندی و پکیج‌ها

از `~/projects/winapps`:

```fish
./setup.fish init   # انتخاب 2) Proxmox VE و وارد کردن مسیر سه فایل
./setup.fish deps
```

## ۲. SSH

```fish
test -f ~/.ssh/id_ed25519.pub; or ssh-keygen -t ed25519 -N ""
ssh-copy-id root@<PVE-IP>
```

در `~/.ssh/config` (نامک همان `PVE_SSH_HOST`):

```
Host proxmox
    HostName <PVE-IP>
    User root
    IdentityFile ~/.ssh/id_ed25519
```

تست اتصال:

```fish
ssh proxmox qm list
```

## ۳. ساخت VMها

```fish
./setup.fish create-vms
```

اسکریپت ISO پاسخ را در صورت نبود می‌سازد، ISOها را آپلود می‌کند، VM طلایی را نصب و به تمپلیت تبدیل می‌کند و VM دائمی را کلون می‌کند. بعد از چاپ MAC کارت `net0`، همان IP `PVE_MAIN_IP` را در روتر رزرو کن.

## ۴. اجرا

```fish
./setup.fish check
./setup.fish up
```

با `Super+Shift+W` یا `./setup.fish rdp` وصل شو؛ VM موقت با `./setup.fish temp-up` ساخته و با `temp-down` حذف می‌شود.

> ISO پاسخ ساخته‌شده شامل رمز ویندوز و کلید عمومی SSH است؛ آن را امن نگه دارید.
