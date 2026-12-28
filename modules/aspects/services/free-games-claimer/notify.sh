#!/usr/bin/env bash
set -euo pipefail
umask 077

state="${FGC_STATE_DIR:-/var/lib/free-games-claimer}"
data="$state/data"
logs="$state/logs"
previous='{}'
gog='{}'
if [ -s "$state/notify-state.json" ]; then
  previous=$(cat "$state/notify-state.json")
fi
if [ -s "$data/gog.json" ]; then
  gog=$(cat "$data/gog.json")
fi

diffout=$(jq -n --argjson previous "$previous" --argjson gog "$gog" -f "$FGC_CLAIM_DIFF")
mapfile -t lines < <(jq -r '.lines[]' <<<"$diffout")

status="not started"
if [ -s "$logs/gog.status" ]; then
  status=$(cat "$logs/gog.status")
fi
if [ "$status" != 0 ]; then
  lines+=("Store gog run failed (status $status). Check the free-games-claimer service journal and gog.log.")
  if grep -qE "Not signed in anymore|headed login required" "$logs/gog.log" 2>/dev/null; then
    lines+=("gog needs login: follow docs/services/free-games-claimer.md for a headed run.")
  fi
  if grep -qi "captcha" "$logs/gog.log" 2>/dev/null; then
    lines+=("gog encountered a captcha: follow docs/services/free-games-claimer.md for a headed run.")
  fi
fi
if [ "${SERVICE_RESULT:-success}" != success ]; then
  lines+=("Claimer service finished with ${SERVICE_RESULT:-unknown} (exit ${EXIT_STATUS:-unknown}).")
fi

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

jq '.state' <<<"$diffout" >"$state/notify-state.json.new"
mv "$state/notify-state.json.new" "$state/notify-state.json"
