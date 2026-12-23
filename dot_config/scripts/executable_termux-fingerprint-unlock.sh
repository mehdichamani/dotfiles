#!/usr/bin/env sh
# ==============================================================================
# termux-fingerprint-unlock.sh
# Phone-side helper for the PC unlock flow.
# Runs Termux:API's biometric prompt and exits 0 only when a fingerprint matched.
# Invoked over SSH by /usr/local/libexec/unreal-phone-fingerprint on the PC.
#
# The prompt cannot stay visible across the phone's lock screen: unlocking the
# phone dismisses the first prompt. Retry a couple of times so a fresh prompt
# appears right after the phone is unlocked.
# ==============================================================================
set -eu

TITLE="${1:-Unlock PC}"
DESCRIPTION="${2:-Touch the sensor to unlock}"
CANCEL="${3:-Cancel}"
MAX_ATTEMPTS="${4:-3}"
case "$MAX_ATTEMPTS" in
    ''|*[!0-9]*) MAX_ATTEMPTS=3 ;;
esac
[ "$MAX_ATTEMPTS" -ge 1 ] 2>/dev/null || MAX_ATTEMPTS=1
RETRY_DELAY=0.6

FP="${PREFIX:-/data/data/com.termux/files/usr}/bin/termux-fingerprint"

if [ ! -x "$FP" ]; then
    echo "termux-fingerprint not available" >&2
    exit 2
fi

attempt=1
RESULT=""
while [ "$attempt" -le "$MAX_ATTEMPTS" ]; do
    RESULT="$("$FP" -t "$TITLE" -d "$DESCRIPTION" -c "$CANCEL" 2>&1 || true)"

    if printf '%s' "$RESULT" | grep -q '"auth_result"[[:space:]]*:[[:space:]]*"AUTH_RESULT_SUCCESS"' \
       && printf '%s' "$RESULT" | grep -q '"errors"[[:space:]]*:[[:space:]]*\[\]'; then
        printf '%s\n' "$RESULT"
        exit 0
    fi

    attempt=$((attempt + 1))
    if [ "$attempt" -le "$MAX_ATTEMPTS" ]; then
        sleep "$RETRY_DELAY"
    fi
done

printf '%s\n' "$RESULT"
exit 1
