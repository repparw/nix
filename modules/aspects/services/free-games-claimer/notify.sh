#!/usr/bin/env bash
set -euo pipefail
umask 077

state="${FGC_STATE_DIR:-/var/lib/free-games-claimer}"
notify_state="${FGC_NOTIFY_STATE_DIR:-$state}"
data="$state/data"
logs="$state/logs"
read_skipped=3

run_as_fgc() {
  if [ "$(id -u)" -eq 0 ]; then
    setpriv --reuid=fgc --regid=fgc --clear-groups --no-new-privs -- "$@"
  else
    "$@"
  fi
}

# Verify privilege drop before reading untrusted files or touching state.
run_as_fgc true

# Read an fgc-owned regular, non-empty, non-symlink file into FGC_FILE_CONTENT.
# Returns 0 if read, 1 if deliberately skipped (missing, empty, non-regular, or
# symlinked). Exits non-zero immediately on privilege-drop or unexpected read errors.
FGC_FILE_CONTENT=""
read_fgc_file() {
  local path="$1"
  local content rc=0
  FGC_FILE_CONTENT=""
  # shellcheck disable=SC2016
  content=$(run_as_fgc "$BASH" -c '
    path="$1"
    skip="$2"
    dir=$(dirname -- "$path")
    if [ -L "$dir" ] || [ ! -e "$dir" ] || [ ! -d "$dir" ]; then
      exit "$skip"
    fi
    if [ ! -x "$dir" ]; then
      printf "Cannot traverse %s\n" "$dir" >&2
      exit 1
    fi
    if [ -L "$path" ] || [ ! -e "$path" ] || [ ! -f "$path" ] || [ ! -s "$path" ]; then
      exit "$skip"
    fi
    cat -- "$path"
  ' _ "$path" "$read_skipped") || rc=$?
  if [ "$rc" -eq 0 ]; then
    FGC_FILE_CONTENT="$content"
    return 0
  fi
  if [ "$rc" -eq "$read_skipped" ]; then
    return 1
  fi
  exit "$rc"
}

previous='{}'
epic='{}'
gog='{}'
if [ ! -L "$notify_state/notify-state.json" ] && [ -f "$notify_state/notify-state.json" ] && [ -s "$notify_state/notify-state.json" ]; then
  previous=$(cat -- "$notify_state/notify-state.json")
elif [ "$notify_state" != "$state" ]; then
  if read_fgc_file "$state/notify-state.json" && jq -e 'type == "object"' >/dev/null 2>&1 <<<"$FGC_FILE_CONTENT"; then
    previous="$FGC_FILE_CONTENT"
  fi
fi
if read_fgc_file "$data/epic-games.json"; then
  epic="$FGC_FILE_CONTENT"
fi
if read_fgc_file "$data/gog.json"; then
  gog="$FGC_FILE_CONTENT"
fi

diffout=$(jq -n \
  --argjson previous "$previous" \
  --argjson epic "$epic" \
  --argjson gog "$gog" \
  -f "$FGC_CLAIM_DIFF")

mapfile -t lines < <(jq -r '.lines[]' <<<"$diffout")
for store in epic-games gog; do
  status="not started"
  if read_fgc_file "$logs/$store.status"; then
    if [[ "$FGC_FILE_CONTENT" =~ ^([0-9]+|pending)$ ]]; then
      status="$FGC_FILE_CONTENT"
    else
      status="invalid"
    fi
  fi
  if [ "$status" != 0 ]; then
    lines+=("Store $store run failed (status $status). Check the free-games-claimer service journal and $store.log.")
    if read_fgc_file "$logs/$store.log"; then
      if grep -q "Not signed in anymore" <<<"$FGC_FILE_CONTENT"; then
        lines+=("$store needs login: enable FGC_ENABLE_VNC=1 via a runtime systemd override, tunnel ssh -N -L 5900:127.0.0.1:5900 pi, and authenticate with vnc.passwd (see docs/services/free-games-claimer.md).")
      fi
      if grep -qi "captcha" <<<"$FGC_FILE_CONTENT"; then
        lines+=("$store encountered a captcha: enable FGC_ENABLE_VNC=1 via a runtime systemd override, tunnel port 5900 over SSH, and authenticate with vnc.passwd (see docs/services/free-games-claimer.md).")
      fi
    fi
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
