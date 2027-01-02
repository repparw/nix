#!/usr/bin/env bash
set -euo pipefail

logs="${FGC_STATE_DIR:?}/logs"
: >"$logs/gog.log"
printf '%s pending\n' "$INVOCATION_ID" >"$logs/gog.status"

# GOG runs headless by default; SHOW=1 starts Xvfb and FGC_ENABLE_VNC=1
# opts into x11vnc on loopback for interactive login/captcha recovery.
if [[ "${SHOW:-0}" == 1 ]]; then
  if [ "${1:-}" != --with-display ]; then
    exec xvfb-run -d -w 0 -s '-screen 0 1920x1080x24' "$BASH" "$0" --with-display
  fi
  if [ "${FGC_ENABLE_VNC:-0}" = "1" ]; then
    x11vnc -display "$DISPLAY" -localhost -forever -nopw -rfbport 5900 -quiet &
    vnc_pid=$!
    trap 'kill "$vnc_pid" 2>/dev/null || true; wait "$vnc_pid" || true' EXIT
  fi
fi

echo "=== gog: run started ==="
store_rc=0
node "${FGC_CLAIMER_DIR:?}/gog.js" >"$logs/gog.log" 2>&1 || store_rc=$?
if (( store_rc )); then echo "=== gog: failed (exit $store_rc) ==="; fi
printf '%s %s\n' "$INVOCATION_ID" "$store_rc" >"$logs/gog.status"
tail -n 5 "$logs/gog.log" || true
case "$store_rc" in
  0|75) exit "$store_rc" ;;
  *) exit 1 ;;
esac
