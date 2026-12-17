#!/usr/bin/env bash
set -euo pipefail
umask 077

state="${FGC_STATE_DIR:-/var/lib/free-games-claimer}"
notify_state="${FGC_NOTIFY_STATE_DIR:-$state}"
data="$state/data"
logs="$state/logs"

run_as_fgc() {
  if [ "$(id -u)" -eq 0 ]; then
    setpriv --reuid=fgc --regid=fgc --clear-groups --no-new-privs -- "$@"
  else
    "$@"
  fi
}

read_fgc_file() {
  local path="$1"
  # shellcheck disable=SC2016
  run_as_fgc "$BASH" -c '
    path="$1"
    dir=$(dirname -- "$path")
    [ ! -L "$dir" ] && [ ! -L "$path" ] && [ -f "$path" ] && [ -s "$path" ] || exit 1
    cat -- "$path"
  ' _ "$path"
}

grep_fgc_file() {
  local path="$1"
  shift
  # shellcheck disable=SC2016
  run_as_fgc "$BASH" -c '
    path="$1"
    shift
    dir=$(dirname -- "$path")
    [ ! -L "$dir" ] && [ ! -L "$path" ] && [ -f "$path" ] || exit 1
    grep "$@" -- "$path"
  ' _ "$path" "$@"
}

previous='{}'
epic='{}'
gog='{}'
if [ ! -L "$notify_state/notify-state.json" ] && [ -f "$notify_state/notify-state.json" ] && [ -s "$notify_state/notify-state.json" ]; then
  previous=$(cat -- "$notify_state/notify-state.json")
elif [ "$notify_state" != "$state" ]; then
  if legacy_previous=$(read_fgc_file "$state/notify-state.json" 2>/dev/null) && jq -e 'type == "object"' >/dev/null 2>&1 <<<"$legacy_previous"; then
    previous="$legacy_previous"
  fi
fi
if content=$(read_fgc_file "$data/epic-games.json" 2>/dev/null); then
  epic="$content"
fi
if content=$(read_fgc_file "$data/gog.json" 2>/dev/null); then
  gog="$content"
fi

diffout=$(jq -n \
  --argjson previous "$previous" \
  --argjson epic "$epic" \
  --argjson gog "$gog" \
  -f "$FGC_CLAIM_DIFF")

mapfile -t lines < <(jq -r '.lines[]' <<<"$diffout")
for store in epic-games gog; do
  status="not started"
  if raw_status=$(read_fgc_file "$logs/$store.status" 2>/dev/null); then
    if [[ "$raw_status" =~ ^([0-9]+|pending)$ ]]; then
      status="$raw_status"
    else
      status="invalid"
    fi
  fi
  if [ "$status" != 0 ]; then
    lines+=("Store $store run failed (status $status). Check the free-games-claimer service journal and $store.log.")
  fi
  if [ "$status" != 0 ] && grep_fgc_file "$logs/$store.log" -q "Not signed in anymore" 2>/dev/null; then
    lines+=("$store needs login: tunnel ssh -N -L 5900:127.0.0.1:5900 pi, then connect a VNC viewer during the run.")
  fi
  if [ "$status" != 0 ] && grep_fgc_file "$logs/$store.log" -qi "captcha" 2>/dev/null; then
    lines+=("$store encountered a captcha. Connect a VNC viewer over SSH while the run is waiting.")
  fi
done
if [ "${SERVICE_RESULT:-success}" != success ]; then
  lines+=("Claimer service finished with ${SERVICE_RESULT:-unknown} (exit ${EXIT_STATUS:-unknown}).")
fi

# Batch every event instead of silently truncating the report. Keep each
# message below Discord's limit, including supplementary Unicode characters.
header='**free-games-claimer**'
message="$header"
for line in "${lines[@]}"; do
  [ -n "$line" ] || continue
  if (( ${#line} > 850 )); then
    line="${line:0:800}… (truncated; see claim database)"
  fi
  if (( ${#message} + ${#line} + 1 > 900 )); then
    discord-notify post "$message"
    message="$header"
  fi
  message+=$'\n'"$line"
done
if [ "$message" != "$header" ]; then
  discord-notify post "$message"
fi

tmp_state=$(mktemp "$notify_state/notify-state.json.XXXXXX")
if jq '.state' <<<"$diffout" >"$tmp_state"; then
  mv -f -- "$tmp_state" "$notify_state/notify-state.json"
else
  rm -f -- "$tmp_state"
  exit 1
fi
