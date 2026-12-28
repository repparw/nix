#!/usr/bin/env bash
set -euo pipefail
umask 077

state="${FGC_STATE_DIR:-/var/lib/free-games-claimer}"
notify_state="${FGC_NOTIFY_STATE_DIR:-$state}"
data="$state/data"
logs="$state/logs"

read_input() {
  local -a as_user=()
  # Only the old root-owned notification history requires privileged access.
  if [[ "$2" != notify-state.json && "$EUID" -eq 0 ]]; then
    as_user=(setpriv --reuid=fgc --regid=fgc --clear-groups --no-new-privs --)
  fi
  "${as_user[@]}" python3 -IS - "$@" <<'PY'
import errno
import os
import stat
import sys

directory, name, fallback = sys.argv[1:]
fallback = fallback.encode()


def read():
    parent = os.open(directory, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fd = os.open(name, os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
    finally:
        os.close(parent)
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode) or not info.st_size:
        os.close(fd)
        return fallback
    with os.fdopen(fd, "rb") as stream:
        if name == "gog.status":
            status = stream.read().rstrip(b"\n")
            return status if status.isdigit() or status == b"pending" else b"invalid"
        if name == "notify-state.json":
            import json
            if info.st_uid != os.geteuid() or info.st_nlink != 1:
                return fallback
            try:
                obj = json.loads(stream.read().decode("utf-8"))
            except ValueError as exc:
                sys.exit(f"Invalid legacy notify-state.json: {exc}")
            if not isinstance(obj, dict) or not all(isinstance(v, str) for v in obj.values()):
                sys.exit("Invalid legacy notify-state.json: expected string values")
            return json.dumps(obj).encode()
        return stream.read()


try:
    sys.stdout.buffer.write(read())
except OSError as exc:
    if exc.errno not in (errno.ENOENT, errno.ELOOP, errno.ENOTDIR, errno.ENXIO):
        raise
    sys.stdout.buffer.write(fallback)
PY
}

gog=$(read_input "$data" gog.json '{}')
previous='{}'
if [ ! -L "$notify_state/notify-state.json" ] && [ -s "$notify_state/notify-state.json" ] && [ -f "$notify_state/notify-state.json" ]; then
  previous=$(cat -- "$notify_state/notify-state.json")
elif [ "$notify_state" != "$state" ]; then
  previous=$(read_input "$state" notify-state.json '{}')
fi

diffout=$(jq -n --argjson previous "$previous" --argjson gog "$gog" -f "$FGC_CLAIM_DIFF")
mapfile -t lines < <(jq -r '.lines[]' <<<"$diffout")
status=$(read_input "$logs" gog.status 'not started')
if [ "$status" != 0 ]; then
  lines+=("Store gog run failed (status $status). Check the free-games-claimer service journal and gog.log.")
  log=$(read_input "$logs" gog.log "")
  if [[ -n "$log" ]]; then
    recovery="rerun with FGC_ENABLE_VNC=1 and SHOW=1, tunnel ssh -N -L 5900:127.0.0.1:5900 pi, and connect a VNC viewer."
    if grep -Eq 'Not signed in anymore|headed login required' <<<"$log"; then
      lines+=("gog needs login: $recovery")
    fi
    if grep -qi "captcha" <<<"$log"; then
      lines+=("gog encountered a captcha: $recovery")
    fi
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

tmp_state=$(mktemp "$notify_state/notify-state.json.XXXXXX")
if jq '.state' <<<"$diffout" >"$tmp_state"; then
  mv -f -- "$tmp_state" "$notify_state/notify-state.json"
else
  rm -f -- "$tmp_state"
  exit 1
fi
