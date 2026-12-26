#!/usr/bin/env bash
set -euo pipefail

state="${FGC_STATE_DIR:?FGC_STATE_DIR is required}"
claimer_dir="${FGC_CLAIMER_DIR:?FGC_CLAIMER_DIR is required}"
logs="$state/logs"
printf 'pending\n' >"$logs/gog.status"

# GOG runs headless by default; SHOW=1 starts Xvfb and FGC_ENABLE_VNC=1
# opts into x11vnc on loopback for interactive login/captcha recovery.
export SHOW="${SHOW:-0}"
if [ "$SHOW" = 1 ]; then
  if [ "${1:-}" != --with-display ]; then
    exec xvfb-run -d -w 0 -s '-screen 0 1920x1080x24' "$BASH" "$0" --with-display
  fi
  if [ "${FGC_ENABLE_VNC:-0}" = "1" ]; then
    x11vnc -display "$DISPLAY" -localhost -forever -nopw -rfbport 5900 -quiet &
    vnc_pid=$!
    trap 'kill "$vnc_pid" 2>/dev/null || true' EXIT
  fi
fi

echo "=== gog: run started ==="
if node "$claimer_dir/gog.js" >"$logs/gog.log" 2>&1; then
  store_rc=0
else
  store_rc=$?
  echo "=== gog: failed (exit $store_rc) ==="
fi
printf '%s\n' "$store_rc" >"$logs/gog.status"
tail -n 5 "$logs/gog.log" || true
if [ "$store_rc" -eq 0 ] || [ "$store_rc" -eq 75 ]; then
  exit "$store_rc"
fi
exit 1
