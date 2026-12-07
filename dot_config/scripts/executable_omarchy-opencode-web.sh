#!/usr/bin/env bash
# Desktop launcher for SUPER+A: ensure the OpenCode server is running and open
# its local web UI. oc inherits the shell proxy environment (px).
set -euo pipefail

if command -v notify-send >/dev/null 2>&1; then
  notify-send -a "OpenCode" -i "applications-development" "OpenCode" "Starting…"
fi

if ! fish -l -c 'oc open'; then
  if command -v notify-send >/dev/null 2>&1; then
    notify-send -a "OpenCode" -u critical "OpenCode" "Failed — run: oc logs"
  fi
  exit 1
fi
