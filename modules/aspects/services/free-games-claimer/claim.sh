#!/usr/bin/env bash
set -euo pipefail

state="${FGC_STATE_DIR:?FGC_STATE_DIR is required}"
claimer_dir="${FGC_CLAIMER_DIR:?FGC_CLAIMER_DIR is required}"
logs="$state/logs"
for store in epic-games gog; do
  printf 'pending\n' >"$logs/$store.status"
done

# Epic sits behind a Cloudflare managed challenge that rejects
# headless Chromium (probed 2026-11-08: "Just a moment..."
# interstitial in every headless mode), so it always runs headed
# on Xvfb. GOG has no such gate and runs truly headless; SHOW=1
# through a systemd override flips it to headed for login
# recovery. Xvfb exists only while a claim runs; VNC is disabled
# by default and starts only when FGC_ENABLE_VNC=1.
# Login/captcha recovery: set FGC_ENABLE_VNC=1 (and SHOW=1 for GOG)
# via `systemctl edit --runtime free-games-claimer.service`, tunnel
# `ssh -N -L 5900:127.0.0.1:5900 pi`, start the unit, connect with
# `vncviewer localhost:5900`, then remove the runtime drop-in.
xvfb_pid=
vnc_pid=
# shellcheck disable=SC2329
cleanup() {
  if [ -n "$vnc_pid" ]; then
    kill "$vnc_pid" 2>/dev/null || true
  fi
  if [ -n "$xvfb_pid" ]; then
    kill "$xvfb_pid" 2>/dev/null || true
  fi
}
trap cleanup EXIT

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
if [ "${FGC_ENABLE_VNC:-0}" = "1" ]; then
  x11vnc -display :99 -localhost -forever -nopw -rfbport 5900 -quiet &
  vnc_pid=$!
fi

rc=0
for store in epic-games gog; do
  case "$store" in
    epic-games) store_show=1 ;;
    *) store_show="${SHOW:-0}" ;;
  esac
  echo "=== $store: run started ==="
  if SHOW="$store_show" node "$claimer_dir/$store.js" >"$logs/$store.log" 2>&1; then
    printf '0\n' >"$logs/$store.status"
  else
    store_rc=$?
    printf '%s\n' "$store_rc" >"$logs/$store.status"
    if [ "$store_rc" -eq 75 ]; then
      if [ "$rc" -eq 0 ]; then rc=75; fi
    else
      rc=1
    fi
    echo "=== $store: failed (exit $store_rc) ==="
  fi
  tail -n 5 "$logs/$store.log" || true
done
exit "$rc"
