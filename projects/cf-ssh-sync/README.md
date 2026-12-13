# Cloudflare Worker Vault & SSH Sync (`cf-ssh-sync`)

یک «انبار داده‌ی رمزنگاری‌شده» روی Cloudflare Workers + KV برای پشتیبان‌گیری از `~/.ssh` و `~/.ssh/secrets/`.

> رمزنگاری کاملاً سمت کلاینت انجام می‌شود (`age` با حالت passphrase). ورکر فقط بایت‌های رمزشده را ذخیره و تحویل می‌دهد و هیچ‌گاه کلید یا متن آشکار نمی‌بیند.

---

## ⚙️ معماری

- **ذخیره‌سازی:** یک blob رمزنگاری‌شده در Cloudflare KV (`ssh_payload`) + ۵ اسنپ‌شات تاریخی (`ssh_payload_v1..v5`) + متادیتا (`ssh_payload_meta`).
- **رمزنگاری:** سمت کلاینت با `age -p` (scrypt + ChaCha20-Poly1305). کلید/هویت جداگانه‌ای وجود ندارد؛ همان passphrase روی هر دستگاه کافی است.
- **احراز هویت:** آپلود با هدر `X-Sync-Token` (متغیر `SYNC_TOKEN` در ورکر). دریافت عمومی است ولی داده رمزنگاری‌شده است.
- **جلوگیری از بازنویسی:** هر آپلود `rev` را یک واحد بالا می‌برد. کلاینت `rev` قبلی را در `If-Match` می‌فرستد و در صورت اختلاف، ورکر `409` می‌دهد تا `sm` به‌جای آخرین‌نویسنده‌برنده، تعارض را گزارش کند.
- **کلاینت:** `sm` (یک فایل پایتون + رپرهای نازک Fish/PowerShell). ورکر هیچ اسکریپت کلاینتی سرو نمی‌کند.

### API

| متد | مسیر | توضیح |
|-----|------|-------|
| `GET` | `/data` | آخرین blob رمزنگاری‌شده |
| `GET` | `/data?v=N` | اسنپ‌شات `N` (۱ تا ۵) |
| `POST` | `/data` | آپلود (نیازمند `X-Sync-Token`، اختیاری `If-Match`) |
| `GET` | `/api/meta` | `{ rev, updated, size, device }` |
| `GET` | `/api/history` | فهرست ۵ اسنپ‌شات اخیر |

---

## 🔍 ابزار کلاینت (`sm`)

هسته در `~/.config/scripts/sm.py` است و رپرهای نازک `sm` (Fish) و `sm.ps1` (PowerShell) فقط آن را صدا می‌زنند:

```fish
# ۱. همگام‌سازی مستقیم Peer-to-Peer
sm sync              # همگام‌سازی با همه پیرهای فعال (devices.toml)
sm sync work         # تعاملی: Push / Pull / Mirror / Details
sm sync work -d      # نمایش خط‌به‌خط تفاوت‌ها
sm sync work -m      # Push + حذف فایل‌های مازاد روی پیر
sm sync work -n      # Dry-run

# ۲. والت ابری
sm push              # آرشیو + رمزنگاری با age + آپلود (نام قدیمی: send)
sm push --force      # نادیده‌گرفتن تعارض rev
sm pull              # دریافت، نمایش diff و اعمال (نام قدیمی: get)
sm pull -v 2         # دریافت اسنپ‌شات مشخص
sm pull --prune      # + حذف فایل‌های محلی که در اسنپ‌شات نیستند

# ۳. وضعیت و تاریخچه
sm status            # مقایسه ~/.ssh محلی با آخرین اسنپ‌شات
sm history           # ۵ اسنپ‌شات اخیر ابری
sm doctor            # وابستگی‌ها (tar/age)، مسیرها، مجوزها، rev و دسترسی والت

# ۴. برگشت‌پذیری محلی
sm backup            # فهرست بکاپ‌های محلی (~/.local/state/sm/backups)
sm undo              # بازگرداندن آخرین تغییر (mirror)
sm restore 2         # بازیابی بکاپ شماره ۲

# ۵. آزمایش بدون لمس ~/.ssh واقعی
sm --root /tmp/smt doctor
```

پیش از هر `pull` و `sync-pull` یک بکاپ کامل از `~/.ssh` در `~/.local/state/sm/backups/` ساخته می‌شود (۱۰ نسخه اخیر) و هر نوشتن در `journal.json` ثبت می‌شود؛ اگر عملیاتی نیمه‌کاره بماند `sm doctor` گزارش می‌دهد.

---

## 🚀 راه‌اندازی و دیپلوی

### ۱. دریافت توکن دسترسی Cloudflare
جهت ساخت و دریافت توکن API کلادفلر با دسترسی‌های کامل و استاندارد رانگلر، به مستندات [Cloudflare Wrangler Token](../../Notes/Tech/Security/Cloudflare%20Wrangler%20Token.md) (مسیر `~/Notes/Tech/Security/Cloudflare Wrangler Token.md`) مراجعه کنید.

### ۲. تعریف مقادیر سکرت در سیستم و اتصال `.env`
مقادیر توکن و شناسه اکانت را در والت امن سیستم ذخیره کنید (در این دستگاه: `~/.ssh/secrets/cloudflare/mahdi-chamani20.env`):
```bash
CLOUDFLARE_API_TOKEN="توکن_دریافت_شده"
CLOUDFLARE_ACCOUNT_ID="شناسه_اکانت_کلادفلر"
```

سپس در پوشه پروژه روی سیستم واقعی (`~/projects/cf-ssh-sync`)، سیم‌لینک فایل `.env` را به والت ایجاد کنید (همیشه باید از این سیم‌لینک استفاده شود تا رانگلر سکرت‌ها را بخواند و فایلی وارد مخزن گیت نشود؛ این فایل در `.gitignore` نادیده گرفته شده است):
```bash
ln -sf ~/.ssh/secrets/cloudflare/mahdi-chamani20.env ~/projects/cf-ssh-sync/.env
```

### ۳. ساخت پایگاه داده KV (در صورت راه‌اندازی اولیه)
اگر بار اول است که ورکر را راه‌اندازی می‌کنید، Namespace مربوط به KV را بسازید:
```bash
npm run w -- kv namespace create SSH_KV
```
سپس مقدار `id` برگردانده شده را در فایل `wrangler.toml` قرار دهید.

### ۴. تنظیم توکن هماهنگ‌سازی (Secret)
رمز عبور یا کلید اعتبارسنجی ورکر (`SYNC_TOKEN`) را با دستور زیر در ورکر ثبت کنید:
```bash
npm run w -- secret put SYNC_TOKEN
```

### ۵. دیپلوی نهایی و تست
```bash
# دیپلوی ورکر روی کلادفلر
npm run deploy

# تست و توسعه محلی (در صورت نیاز)
npm run dev

# مشاهده زنده لاگ‌های ورکر
npm run tail
```
