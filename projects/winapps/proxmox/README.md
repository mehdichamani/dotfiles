# بک‌اند Proxmox برای WinApps

این پوشه ابزار ساخت و مستندات راه‌اندازی VM بومی ویندوز روی Proxmox VE را نگه می‌دارد؛ روی سیستم محلی Omarchy فقط کلاینت RDP (Remmina یا fallback آن FreeRDP)، دیمن idle و ویجت اجرا می‌شوند. بک‌اند Docker محلی همچنان دست‌نخورده و پیش‌فرض است.

## معماری

- **تمپلیت Golden:** VM شناسه `9000` (و پس از هر `temp-snapshot` به‌صورت چرخشی `9001`/`9000`) با نام `winapps-golden`. ویندوز ۱۱ (Tiny11 25H2) با نصب خودکار از ISO پاسخ نصب می‌شود.
- **VM دائمی:** شناسه `110` با نام `winapps`، کلون کامل از تمپلیت (`qm clone --full 1`)؛ به تمپلیت وابسته نیست و بعداً هم می‌تواند به‌روزرسانی شود.
- **VM موقت:** شناسه `111` با نام `winapps-temp`، لینکد کلون سریع (`qm clone --full 0`) که با `temp-down` خاموش و کامل حذف می‌شود و با هر `temp-up` دوباره ساخته می‌شود.
- شناسه تمپلیت فعال در `~/.local/state/winapps/pve-state.json` ثبت می‌شود؛ IPهای کش‌شده هم همان‌جا هستند.

### مشخصات VM

| مورد | مقدار |
| :--- | :--- |
| ماشین/فریمور | `q35`، `OVMF` با Secure Boot (`ms-cert=2023k`)، TPM 2.0 |
| CPU / RAM | `cpu: host`، ۳ هسته، ۵۱۲۰ مگابایت رم، balloon 2048 |
| دیسک | `sata0` روی `local-lvm`، ۶۴ گیگابایت thin با `discard=on,ssd=1` |
| شبکه | `net0` از نوع `e1000` روی `vmbr0` (LAN)، `net1` از نوع `e1000` با `tag=400` (VLAN دوربین‌ها) |
| مهمان | QEMU Guest Agent، درایورهای VirtIO `w11`، OpenSSH Server روی ۲۲ (فقط کلید)، RDP روی ۳۳۸۹ با NLA، UAC خاموش، auto-logon |
| بوت | ابتدا `ide2` (ISO نصب)، بعد از نصب فقط `sata0` |

هر دو کارت شبکه DHCP می‌گیرند؛ متریک کارت LAN (`net0`) پایین‌تر تنظیم می‌شود تا مسیر پیش‌فرض اصلی از LAN باشد. IP مهمان با Guest Agent خوانده می‌شود (`qm guest cmd <vmid> network-get-interfaces`) و در نبود Agent از ARP/nmap روی خود Proxmox به‌دست می‌آید.

## ساخت ISO پاسخ

راهنمای کامل راه‌اندازی از صفر در [SETUP.md](SETUP.md) آمده است.

پیش‌نیازها: `7z`، `mkisofs`، `python3` (بسته‌های `7zip` و `cdrtools` با `./setup.fish deps` نصب می‌شوند)، فایل ISO ویرتیو (`virtio-win-0.1.302.iso`) و بسته `OpenSSH-Win64.zip`. فایل `.env` پروژه باید `USERNAME`/`WINAPPS_USERNAME` و `PASSWORD` داشته باشد.

مسیرهای ISO ویرتیو و OpenSSH در `./setup.fish init` پرسیده و در `.env` به‌صورت
`WINAPPS_VIRTIO_ISO` و `WINAPPS_OPENSSH_ZIP` ذخیره می‌شوند؛ بعد از آن:

```fish
./setup.fish build-answer-iso
```

یا با مسیرهای دستی (فلگ‌ها بر `.env` اولویت دارند):

```fish
./proxmox/build-answer-iso.sh \
  --virtio-iso /path/to/virtio-win.iso \
  --openssh-zip /path/to/OpenSSH-Win64.zip
```

خروجی پیش‌فرض `proxmox/dist/winapps-answer.iso` (~۱۰۶ مگابایت) است. اسکریپت:

1. اعتبارنامه ویندوز را از `.env` می‌خواند و قالب‌های `answer/autounattend.xml.tmpl` و `answer/winapps/firstlogon.ps1.tmpl` را رندر می‌کند.
2. کلید عمومی `~/.ssh/id_ed25519.pub` را در ISO قرار می‌دهد (با گزینه `--authorized-keys` قابل تغییر).
3. درایورهای `w11` ویرتیو و `qemu-ga-x86_64.msi` را از ISO ویرتیو استخراج می‌کند.
4. `oem/RDPApps.reg` و `oem/install.bat` پروژه و `OpenSSH-Win64.zip` را اضافه می‌کند.
5. ISO با لیبل `WINAPPS_ANS` می‌سازد. قالب‌ها و اسکریپت‌های داخل مخزن هیچ رمز واقعی ندارند.

> ISO ساخته‌شده شامل رمز ویندوز و کلید عمومی SSH است؛ آن را فقط در حافظه امن/Proxmox نگه دارید و در مخزن ذخیره نکنید.

فایل ISO را به Proxmox کپی کنید:

```fish
scp proxmox/dist/winapps-answer.iso proxmox:/var/lib/vz/template/iso/winapps-answer.iso
```

ISO نصب Tiny11 (مثل `tiny11core_25H2_Nov25.iso`) هم باید در `/var/lib/vz/template/iso/` باشد.

## ساخت VM طلایی و نصب ویندوز (از صفر)

ساخت خودکار تمپلیت Golden و VM دائمی:

```fish
./setup.fish create-vms
```

اسکریپت ISOهای لازم را در صورت نبود آپلود می‌کند، VM طلایی را می‌سازد، تا آماده‌شدن نصب و firstlogon صبر می‌کند، ISOها را جدا و آن را تمپلیت می‌کند و VM دائمی `110` را کلون می‌کند. VM موقت `111` را بعداً `temp-up` می‌سازد.

روش دستی روی Proxmox (SSH alias `proxmox`):

```bash
qm create 9000 --name winapps-golden --ostype win11 --machine q35 --bios ovmf \
  --cpu host --cores 3 --sockets 1 --memory 5120 --balloon 2048 --vga std \
  --agent enabled=1 --onboot 0 \
  --net0 e1000,bridge=vmbr0 --net1 e1000,bridge=vmbr0,tag=400 \
  --efidisk0 local-lvm:0,efitype=4m,ms-cert=2023k,pre-enrolled-keys=1,size=4M \
  --tpmstate0 local-lvm:0,version=v2.0 \
  --sata0 local-lvm:64,discard=on,ssd=1 \
  --ide2 local:iso/tiny11core_25H2_Nov25.iso,media=cdrom \
  --sata1 local:iso/winapps-answer.iso,media=cdrom \
  --boot 'order=ide2;sata0'
qm start 9000
```

- درایورهای SATA و `e1000` عمداً انتخاب شده‌اند تا نصب‌کننده ویندوز بدون نیاز به بارگذاری دستی درایور جلو برود؛ درایورهای VirtIO در اولین ورود (firstlogon) با `pnputil` نصب می‌شوند.
- نصب و firstlogon به‌صورت خودکار انجام می‌شود؛ پس از بالا آمدن دسکتاپ و اتمام `C:\winapps-firstlogon.log`، صحت RDP/SSH و Guest Agent را بررسی کنید:
  ```bash
  qm guest cmd 9000 get-osinfo
  qm guest cmd 9000 network-get-interfaces
  ```
- سپس ISOها را جدا و ترتیب بوت را روی دیسک تنظیم کنید، ویندوز را تمیز خاموش کنید و VM را به تمپلیت تبدیل کنید:
  ```bash
  qm set 9000 --delete ide2 --delete sata1 --boot order=sata0
  qm template 9000
  ```

### ساخت VM دائمی و موقت

```bash
qm clone 9000 110 --name winapps --full 1
qm clone 9000 111 --name winapps-temp --full 0
```

روی سیستم محلی، `./setup.fish init` را اجرا کنید و بک‌اند `Proxmox VE` را انتخاب کنید؛ ویزارد SSH host، VM IDها و **IP ثابت VM اصلی** (رزرو‌شده در روتر) را در `.env` ذخیره می‌کند. سپس:

```fish
./setup.fish check
./setup.fish up       # VM 110 را روشن/کلون می‌کند و دیمن را استارت می‌زند
./setup.fish temp-up  # VM 111 را به‌صورت لینکد کلون می‌سازد (فقط وقتی VM دائمی خاموش است)
```

- در اجرای `rdp`، IP اصلی مستقیم از `PVE_MAIN_IP` خوانده می‌شود؛ تا وقتی مقدار ثابت تنظیم شده باشد،
  IP discovery با Guest Agent/ARP/nmap انجام نمی‌شود.
- اگر VM خاموش/در suspend باشد یا RDP آماده نباشد، حین انتظار یک toast از OSD ام‌آرچی (یا
  `notify-send` در دسکتاپ دیگر) وضعیت را نشان می‌دهد و بعد از بازشدن پنجره بسته می‌شود.

- `temp-snapshot` ابتدا VM موقت را خاموش می‌کند، از آن کلون کامل می‌سازد و به تمپلیت تبدیل می‌کند، سپس VM موقت و تمپلیت قبلی را حذف می‌کند و شناسه جدید را در `pve-state.json` می‌نویسد؛ هر دو شناسه `9000`/`9001` به‌صورت چرخشی استفاده می‌شوند.
- خاموش‌کردن تمیز VMها از طریق Guest Agent انجام می‌شود (`shutdown /s /t 0 /f`)؛ اگر Agent در دسترس نباشد، ACPI و سپس `forceStop` استفاده می‌شود.

## نکات عملیاتی

- **حالت exclusive:** تا وقتی VM دائمی روشن یا paused است، `temp-up` رد می‌شود و برعکس.
- **پایداری IP:** با اینکه IP با Guest Agent پیدا می‌شود، برای اطمینان می‌توان برای MAC کارت `net0` هر VM در روتر رزرو DHCP تنظیم کرد. MAC هر کلون تازه توسط Proxmox تولید می‌شود.
- **کش IP:** در صورت خاموش‌شدن از مسیر بک‌اند، کش IP پاک می‌شود تا شروع بعدی نشتی تازه بگیرد.
- **فضای دیسک:** کلون کامل هر VM حدود ۹ گیگابایت از thin pool مصرف می‌کند؛ لینکد کلون موقت تقریباً فقط نوشته‌های همان جلسه را مصرف می‌کند.

### هارد اکسترنال روی VM دائمی (USB Passthrough)

هارد اکسترنال ۲ ترابایتی WD My Passport (`UromShisheSachi`) مستقیماً به پورت USB هاست Proxmox وصل است و روی خود هاست مانت نمی‌شود. این هارد فقط به **VM دائمی 110** پاس داده می‌شود تا ویندوز به‌صورت بومی NTFS را بخواند و بنویسد؛ تمپلیت Golden و VM موقت 111 هیچ دسترسی یا کانفیگ USB ندارند.

روی Proxmox:

```bash
qm set 110 -usb0 host=1058:2627,usb3=1
```

- با ماشین `q35` و Windows 11، این تغییر معمولاً به‌صورت hotplug اعمال می‌شود؛ در غیر این صورت VM 110 را تمیز خاموش و دوباره روشن کنید (`./setup.fish down` و `./setup.fish up`).
- در ویندوز، پارتیشن NTFS با لیبل `UromShisheSachi` روی درایو ثابت **`Y:`** مانت است. پارتیشن کوچک `VTOYEFI` حرف درایو ندارد تا اشتباهی تغییر نکند.
- هارد روی هاست Proxmox مانت نمی‌شود؛ چون VMها exclusive هستند، هنگام روشن‌بودن VM 110 فقط خود ویندوز به دیسک دسترسی دارد.
- اگر VM 110 بعداً از تمپلیت بازسازی شد، دستور `qm set 110 -usb0 host=1058:2627,usb3=1` را دوباره اجرا کنید.
- انتقال فایل بین VM و سیستم محلی Omarchy از طریق **drive redirection رمینا** در جلسهٔ RDP انجام می‌شود: `\\tsclient\Home` و `\\tsclient\Programs` در VM دائمی، و `\\tsclient\WinAppsTempShared` و `\\tsclient\Programs` در VM موقت. **LocalSend** هم به‌عنوان روش جایگزین در دسترس است؛ نیازی به اشتراک Samba یا مانت‌کردن `$HOME` روی VM نیست.
