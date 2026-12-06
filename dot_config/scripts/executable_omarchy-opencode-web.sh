#!/usr/bin/env bash
set -euo pipefail

url="http://127.0.0.1:4096"
service="opencode.service"

if command -v notify-send >/dev/null 2>&1; then
  notify-send -a "OpenCode" -i "applications-development" "OpenCode" "Starting OpenCode service…"
fi

# Start if needed (no-op if already active) and wait until the web UI responds.
if ! systemctl --user start "$service"; then
  notify-send -a "OpenCode" -u critical "OpenCode" "Failed to start OpenCode service" 2>/dev/null || true
  exit 1
fi

for _ in $(seq 1 60); do
  if curl -fsS -o /dev/null "$url" 2>/dev/null; then
    exec xdg-open "$url" >/dev/null 2>&1
  fi
  # If the service died while starting, surface the error.
  if ! systemctl --user is-active --quiet "$service"; then
    notify-send -a "OpenCode" -u critical "OpenCode" "OpenCode service exited during startup" 2>/dev/null || true
    exit 1
  fi
  sleep 0.5
done

notify-send -a "OpenCode" -u critical "OpenCode" "OpenCode service did not become ready" 2>/dev/null || true
exit 1
