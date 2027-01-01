#!/usr/bin/env bash
set -euo pipefail

# A second draw while recording toggles the pen. Serialize shortcut presses
# through dispatch so the next status request follows the previous action.
exec 9>"${XDG_RUNTIME_DIR:?}/hex-annotate-toggle.lock"
flock 9

# The destination picker must not block on OAuth or delay a sampled action.
systemctl --user start --no-block hex-annotate-t3.service 9>&- || echo "T3 picker unavailable" >&2

# Hex publishes its API before the capture listener is ready. Only retry
# status after our own cold start, never a recording command.
deadline=0
until report=$(hex annotate status --json); do
  rc=$?
  code=$(jq -er 'select(.status == "error") | .code' <<<"$report") || code=invalid
  if [[ $rc:$code == 3:not-running && $deadline == 0 ]]; then
    hex start 9>&-
    deadline=$((SECONDS + 5))
  elif (( SECONDS < deadline )) && [[ $rc:$code == 3:not-running || $rc:$code == 1:not-ready ]]; then
    sleep 0.2
  else
    echo "Cannot read Hex Annotate state ($code)" >&2
    exit "$rc"
  fi
done

state=$(jq -ser 'select(length == 1) | .[0] | select(.status == "scrawl-capture") | .state' <<<"$report")
case "$state" in
  idle) hex annotate draw ;;
  recording) hex annotate stop ;;
  *) echo "Unexpected Hex Annotate state" >&2; exit 1 ;;
esac
