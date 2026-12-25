#!/usr/bin/env bash
# Desktop launcher for Antigravity Web: ensure the local `agy --hub` server is
# running (or restart it) and open its signed-in web UI URL. Each account has
# its own isolated HOME, hub port and state directory, so several hubs can run
# side by side as different Gemini accounts.
set -euo pipefail
umask 077

action="${1:-open}"
account="${2:-}"
NOTIFY_TITLE="Antigravity"
case "$action" in
  open|restart|stop) ;;
  *)
    echo "Usage: ${0##*/} [open|restart|stop] [account-id]" >&2
    exit 2
    ;;
esac

notify() {
  local urgency="$1" message="$2"
  if command -v notify-send >/dev/null 2>&1; then
    notify-send -a "Antigravity" -u "$urgency" "$NOTIFY_TITLE" "$message" >/dev/null 2>&1 || true
  fi
}

fail() {
  echo "agy-web: $*" >&2
  notify critical "$*"
  exit 1
}

account_tool="${XDG_CONFIG_HOME:-$HOME/.config}/scripts/agy-account"
if [[ -x $account_tool ]]; then
  if [[ -n $account ]]; then
    info="$("$account_tool" info "$account" 2>/dev/null)" || fail "Unknown Antigravity account: $account"
  else
    info="$("$account_tool" info 2>/dev/null || true)"
    [[ -n $info ]] || info='{"id":"main","label":"","primary":true,"hubPort":4400}'
  fi
else
  if [[ -n $account && $account != "main" && $account != "primary" ]]; then
    fail "Account management is not installed"
  fi
  info='{"id":"main","label":"","primary":true,"hubPort":4400}'
fi

ACCOUNT_ID="$(jq -r '.id // "main"' <<<"$info")"
ACCOUNT_LABEL="$(jq -r '.label // ""' <<<"$info")"
PRIMARY="$(jq -r '.primary // false' <<<"$info")"
HUB_PORT="$(jq -r '.hubPort // 4400' <<<"$info")"
PORT="${AGY_HUB_PORT:-$HUB_PORT}"
[[ -n $ACCOUNT_LABEL ]] && NOTIFY_TITLE="Antigravity · $ACCOUNT_LABEL"

STATE_ROOT="${XDG_STATE_HOME:-$HOME/.local/state}/omarchy/agy-web"
if [[ $PRIMARY == "true" ]]; then
  STATE_DIR="$STATE_ROOT"
else
  STATE_DIR="$STATE_ROOT/$ACCOUNT_ID"
fi
PID_FILE="$STATE_DIR/hub.pid"
LOG_FILE="$STATE_DIR/hub.log"
URL_FILE="$STATE_DIR/hub.url"
URL_RE="http://(localhost|127\\.0\\.0\\.1):${PORT}/#[^[:space:]]+"

mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR" 2>/dev/null || true
cd "$HOME"

agy_bin() {
  # Prefer mise's installed binary over its shim or a system copy, so added
  # accounts launched with another HOME run the same CLI version.
  local candidate
  for candidate in \
    "$HOME/.local/share/mise/installs/agy/latest/agy" \
    "/usr/bin/agy"; do
    if [[ -x $candidate ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  while IFS= read -r candidate; do
    [[ -n $candidate ]] || continue
    case "$candidate" in
      */omarchy/agent-accounts/bin/*|*/mise/shims/*|*/mise/installs/*) continue ;;
    esac
    if [[ -x $candidate ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done < <(type -aP agy 2>/dev/null || true)
  return 1
}

hub_code() {
  curl -sS -o /dev/null -m 2 -w '%{http_code}' "http://127.0.0.1:${PORT}/" 2>/dev/null || true
}

hub_ready() {
  case "$(hub_code)" in
    200|302|401|403) return 0 ;;
    *) return 1 ;;
  esac
}

pid_alive() {
  local pid="${1:-}"
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null
}

is_agy_pid() {
  local pid="$1"
  [ -r "/proc/$pid/cmdline" ] || return 1
  local cmdline
  cmdline="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)"
  case "$cmdline" in
    *" --hub"*) ;;
    *) return 1 ;;
  esac
  case "$cmdline" in
    *agy*|*antigravity*) return 0 ;;
    *) return 1 ;;
  esac
}

managed_pid() {
  local pid
  pid="$(cat "$PID_FILE" 2>/dev/null || true)"
  if pid_alive "$pid" && is_agy_pid "$pid"; then
    printf '%s\n' "$pid"
    return 0
  fi
  rm -f "$PID_FILE"
  return 1
}

listener_pids() {
  lsof -nP -t -iTCP:"$PORT" -sTCP:LISTEN 2>/dev/null || true
}

read_url() {
  local url=""
  if [ -s "$URL_FILE" ]; then
    url="$(head -n 1 "$URL_FILE" | tr -d '\r' || true)"
  fi
  if [ -z "$url" ] && [ -s "$LOG_FILE" ]; then
    url="$(grep -aoE "$URL_RE" "$LOG_FILE" | head -n 1 || true)"
    if [ -n "$url" ]; then
      printf '%s\n' "$url" > "$URL_FILE"
    fi
  fi
  if [ -z "$url" ]; then
    return 1
  fi
  printf '%s\n' "$url"
}

open_url() {
  local url="$1"
  if [ -n "${TERMUX_VERSION:-}" ] && command -v termux-open-url >/dev/null 2>&1; then
    termux-open-url "$url" >/dev/null 2>&1 &
  elif command -v xdg-open >/dev/null 2>&1; then
    xdg-open "$url" >/dev/null 2>&1 &
  else
    fail "No browser opener found (install xdg-open)"
  fi
}

stop_hub() {
  local pid
  if pid="$(managed_pid)"; then
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
    for _ in $(seq 1 30); do
      pid_alive "$pid" || break
      sleep 0.1
    done
    if pid_alive "$pid"; then
      kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
    fi
  fi
  rm -f "$PID_FILE"
  # Also stop an unmanaged hub still holding the port so restart can bind it.
  for pid in $(listener_pids); do
    if is_agy_pid "$pid"; then
      kill -TERM "$pid" 2>/dev/null || true
      sleep 0.2
      if pid_alive "$pid"; then
        kill -KILL "$pid" 2>/dev/null || true
      fi
    fi
  done
  for _ in $(seq 1 30); do
    [ -z "$(listener_pids)" ] && break
    sleep 0.1
  done
}

wait_ready() {
  local pid="$1"
  for _ in $(seq 1 80); do
    if ! pid_alive "$pid"; then
      return 1
    fi
    if hub_ready && read_url >/dev/null; then
      return 0
    fi
    sleep 0.25
  done
  return 2
}

start_hub() {
  local bin pid ready
  bin="$(agy_bin)" || fail "agy is not installed"
  if hub_ready; then
    fail "Port $PORT is already in use by another server"
  fi
  rm -f "$URL_FILE"
  : > "$LOG_FILE"
  if [ -x "$account_tool" ]; then
    if command -v setsid >/dev/null 2>&1; then
      setsid "$account_tool" exec "$ACCOUNT_ID" -- "$bin" --hub --hub-port "$PORT" >"$LOG_FILE" 2>&1 </dev/null &
    else
      nohup "$account_tool" exec "$ACCOUNT_ID" -- "$bin" --hub --hub-port "$PORT" >"$LOG_FILE" 2>&1 </dev/null &
    fi
  elif command -v setsid >/dev/null 2>&1; then
    setsid "$bin" --hub --hub-port "$PORT" >"$LOG_FILE" 2>&1 </dev/null &
  else
    nohup "$bin" --hub --hub-port "$PORT" >"$LOG_FILE" 2>&1 </dev/null &
  fi
  pid=$!
  printf '%s\n' "$pid" > "$PID_FILE"
  set +e
  wait_ready "$pid"
  ready=$?
  set -e
  if [ "$ready" -ne 0 ]; then
    if [ "$ready" -eq 1 ]; then
      echo "agy-web: Antigravity hub exited during startup" >&2
    else
      echo "agy-web: Antigravity hub did not become ready on port $PORT" >&2
    fi
    tail -n 20 "$LOG_FILE" >&2 || true
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
    sleep 0.3
    pid_alive "$pid" && kill -KILL -- "-$pid" 2>/dev/null || true
    rm -f "$PID_FILE"
    fail "Failed to start Antigravity hub"
  fi
}

case "$action" in
  stop)
    stop_hub
    ;;
  restart)
    stop_hub
    start_hub
    open_url "$(read_url)"
    ;;
  open)
    if pid="$(managed_pid)"; then
      if hub_ready && read_url >/dev/null; then
        open_url "$(read_url)"
        exit 0
      fi
      set +e
      wait_ready "$pid"
      ready=$?
      set -e
      if [ "$ready" -eq 0 ]; then
        open_url "$(read_url)"
        exit 0
      fi
      tail -n 20 "$LOG_FILE" >&2 || true
      fail "Antigravity hub is not responding"
    fi
    if hub_ready; then
      if url="$(read_url)"; then
        open_url "$url"
        exit 0
      fi
      fail "Port $PORT is already in use by another server"
    fi
    start_hub
    open_url "$(read_url)"
    ;;
esac
