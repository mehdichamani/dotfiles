#!/usr/bin/env bash
# Desktop launcher for OpenCode Web: ensure the server is running (or restart
# it) and open its local web UI. oc inherits the shell proxy environment (px).
set -euo pipefail

action="${1:-open}"
case "$action" in
  open)
    title="Starting…"
    oc_cmd='oc open'
    ;;
  restart)
    title="Restarting…"
    oc_cmd='oc restart; and oc open'
    ;;
  *)
    echo "Usage: ${0##*/} [open|restart]" >&2
    exit 2
    ;;
esac

if command -v notify-send >/dev/null 2>&1; then
  notify-send -a "OpenCode" -i "applications-development" "OpenCode" "$title"
fi

if ! fish -l -c "$oc_cmd"; then
  if command -v notify-send >/dev/null 2>&1; then
    notify-send -a "OpenCode" -u critical "OpenCode" "Failed — run: oc logs"
  fi
  exit 1
fi
