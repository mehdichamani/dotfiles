#!/usr/bin/env bash
# ساخت ISO پاسخ Windows (autounattend + اسکریپت‌های firstlogon + درایورها + OpenSSH)
# برای نصب خودکار VM طلایی WinApps روی Proxmox.
#
# استفاده:
#   ./build-answer-iso.sh [--virtio-iso /path/to/virtio-win.iso] \
#       [--openssh-zip /path/to/OpenSSH-Win64.zip] [--out dist/winapps-answer.iso]
#
# اگر مسیر VirtIO ISO یا OpenSSH zip پاس نشود، از WINAPPS_VIRTIO_ISO و
# WINAPPS_OPENSSH_ZIP داخل .env همین پروژه خوانده می‌شوند (همان‌هایی که
# ./setup.fish init پر می‌کند). خلاصه از ./setup.fish build-answer-iso هم
# قابل اجراست.
#
# اعتبارنامه‌ها و کلید عمومی SSH از .env همین پروژه (WINAPPS_USERNAME/USERNAME
# و PASSWORD) و ~/.ssh/id_ed25519.pub خوانده می‌شوند و فقط داخل ISO قرار می‌گیرند؛
# هیچ رمز یا کلیدی در مخزن ذخیره نمی‌شود.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ENV_FILE="${WINAPPS_ENV_FILE:-$PROJECT_DIR/.env}"

VIRTIO_ISO="${WINAPPS_VIRTIO_ISO:-}"
OPENSSH_ZIP="${WINAPPS_OPENSSH_ZIP:-}"
AUTHORIZED_KEYS="${WINAPPS_AUTHORIZED_KEYS:-$HOME/.ssh/id_ed25519.pub}"
OUT_FILE="$SCRIPT_DIR/dist/winapps-answer.iso"

die() { echo "خطا: $*" >&2; exit 1; }

env_value() {
  python3 - "$ENV_FILE" "$1" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
key = sys.argv[2]
value = ""
try:
    lines = path.read_text(encoding="utf-8").splitlines()
except OSError:
    lines = []
for raw in lines:
    line = raw.strip()
    if not line or line.startswith("#") or "=" not in line:
        continue
    k, v = line.split("=", 1)
    if k.strip() != key:
        continue
    v = v.strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
        v = v[1:-1]
    value = v
print(value)
PY
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --virtio-iso) VIRTIO_ISO="$2"; shift 2 ;;
    --openssh-zip) OPENSSH_ZIP="$2"; shift 2 ;;
    --authorized-keys) AUTHORIZED_KEYS="$2"; shift 2 ;;
    --out) OUT_FILE="$2"; shift 2 ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
    *) die "گزینه ناشناخته: $1" ;;
  esac
done

[[ -f "$ENV_FILE" ]] || die "فایل .env پیدا نشد: $ENV_FILE"
[[ -n "$VIRTIO_ISO" ]] || VIRTIO_ISO="$(env_value WINAPPS_VIRTIO_ISO)"
[[ -n "$OPENSSH_ZIP" ]] || OPENSSH_ZIP="$(env_value WINAPPS_OPENSSH_ZIP)"
[[ -n "$VIRTIO_ISO" && -f "$VIRTIO_ISO" ]] || die "مسیر --virtio-iso (یا WINAPPS_VIRTIO_ISO) معتبر نیست"
[[ -n "$OPENSSH_ZIP" && -f "$OPENSSH_ZIP" ]] || die "مسیر --openssh-zip (یا WINAPPS_OPENSSH_ZIP) معتبر نیست"
[[ -f "$AUTHORIZED_KEYS" ]] || die "فایل کلید عمومی SSH پیدا نشد: $AUTHORIZED_KEYS"

for tool in 7z mkisofs python3; do
  command -v "$tool" >/dev/null 2>&1 || die "ابزار $tool نصب نیست"
done

# اعتبارنامه‌ها را با python می‌خوانیم تا جداکننده‌ها/کاراکترهای خاص امن بمانند.
read -r WINAPPS_USER WINAPPS_PASS < <(python3 - "$ENV_FILE" <<'PY'
import sys
from pathlib import Path
env = {}
for raw in Path(sys.argv[1]).read_text().splitlines():
    line = raw.strip()
    if not line or line.startswith("#") or "=" not in line:
        continue
    k, v = line.split("=", 1)
    v = v.strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
        v = v[1:-1]
    env[k.strip()] = v
user = env.get("USERNAME") or env.get("WINAPPS_USERNAME") or "user"
password = env.get("PASSWORD", "")
if not password:
    raise SystemExit("PASSWORD در .env تنظیم نشده است")
print(user, password)
PY
) || die "خواندن اعتبارنامه‌ها از .env ناموفق بود"
[[ -n "${WINAPPS_USER:-}" && -n "${WINAPPS_PASS:-}" ]] || die "اعتبارنامه‌های ویندوز در .env کامل نیستند"

STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT

mkdir -p "$STAGING/winapps/oem" "$STAGING/winapps/drivers"

# رندر قالب‌ها با جایگزینی امن (بدون sed تا کاراکترهای خاص خراب نشوند)
python3 - "$STAGING" "$PROJECT_DIR" "$WINAPPS_USER" "$WINAPPS_PASS" <<'PY'
import sys
from pathlib import Path

staging = Path(sys.argv[1])
project = Path(sys.argv[2])
user, password = sys.argv[3], sys.argv[4]

def render(src: Path, dst: Path, *, escape_single=False):
    text = src.read_text()
    u = user.replace("'", "''") if escape_single else user
    p = password.replace("'", "''") if escape_single else password
    text = text.replace("__WINAPPS_USERNAME__", u).replace("__WINAPPS_PASSWORD__", p)
    dst.parent.mkdir(parents=True, exist_ok=True)
    dst.write_text(text)

render(project / "proxmox/answer/autounattend.xml.tmpl", staging / "autounattend.xml")
render(project / "proxmox/answer/winapps/firstlogon.ps1.tmpl", staging / "winapps/firstlogon.ps1", escape_single=True)
PY

cp "$PROJECT_DIR/proxmox/answer/winapps/firstlogon.cmd" "$STAGING/winapps/firstlogon.cmd"
cp "$PROJECT_DIR/oem/RDPApps.reg" "$PROJECT_DIR/oem/install.bat" "$PROJECT_DIR/oem/setup-windows.ps1.txt" "$STAGING/winapps/oem/"
cp "$AUTHORIZED_KEYS" "$STAGING/winapps/authorized_keys"
cp "$OPENSSH_ZIP" "$STAGING/winapps/OpenSSH-Win64.zip"

echo "استخراج درایورهای VirtIO (w11) از $(basename "$VIRTIO_ISO") ..."
7z x -y -o"$STAGING/winapps/drivers" "$VIRTIO_ISO" \
  '*/w11/amd64/*' 'amd64/w11/*' \
  'virtio-win_license.txt' 'release-drivers-versions.txt' >/dev/null

echo "استخراج QEMU Guest Agent ..."
7z x -y -o"$STAGING/winapps/guest-agent" "$VIRTIO_ISO" \
  'guest-agent/qemu-ga-x86_64.msi' >/dev/null
cp "$STAGING/winapps/guest-agent/guest-agent/qemu-ga-x86_64.msi" "$STAGING/winapps/qemu-ga-x86_64.msi"
rm -rf "$STAGING/winapps/guest-agent"

mkdir -p "$(dirname "$OUT_FILE")"
echo "ساخت ISO پاسخ در $OUT_FILE ..."
mkisofs -quiet -V WINAPPS_ANS -J -R -o "$OUT_FILE" "$STAGING"

echo "آماده شد: $OUT_FILE ($(du -h "$OUT_FILE" | awk '{print $1}'))"
echo "ISO را در Proxmox در /var/lib/vz/template/iso/winapps-answer.iso قرار دهید."
