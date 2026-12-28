#!/usr/bin/env bash
set -euo pipefail

state="${FGC_STATE_DIR:?FGC_STATE_DIR is required}"
claimer_dir="${FGC_CLAIMER_DIR:?FGC_CLAIMER_DIR is required}"
logs="$state/logs"
printf 'pending\n' >"$logs/gog.status"

xvfb_pid=
vnc_pid=
trap 'kill ${vnc_pid:+$vnc_pid} ${xvfb_pid:+$xvfb_pid} 2>/dev/null || true' EXIT

store_show="${SHOW:-0}"
if [ "$store_show" = 1 ]; then
  export DISPLAY=:99
  Xvfb :99 -screen 0 1920x1080x24 -nolisten tcp &
  xvfb_pid=$!
  for _ in $(seq 1 50); do
    [ -S /tmp/.X11-unix/X99 ] && break
    kill -0 "$xvfb_pid" 2>/dev/null || exit 1
    sleep 0.1
  done
  if [ ! -S /tmp/.X11-unix/X99 ]; then
    echo "Xvfb failed to start" >&2
    exit 1
  fi
  x11vnc -display :99 -localhost -forever -shared -nopw -rfbport 5900 -quiet &
  vnc_pid=$!
fi

echo "=== gog: run started ==="
if SHOW="$store_show" node "$claimer_dir/gog.js" >"$logs/gog.log" 2>&1; then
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
