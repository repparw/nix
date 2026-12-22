#!/usr/bin/env bash
set -euo pipefail
umask 077

state="${FGC_STATE_DIR:-/var/lib/free-games-claimer}"
notify_state="${FGC_NOTIFY_STATE_DIR:-$state}"
data="$state/data"
logs="$state/logs"
read_skipped=3

run_as_fgc() {
  if [ "$EUID" -eq 0 ]; then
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

# Safely import legacy notify-state.json from the fgc-controlled state directory
# without following symlinks or blocking on special files. Legacy files created
# by privileged ExecStopPost are root-owned 0600, so they cannot be read as fgc.
# Returns 0 if a valid legacy state object was read into FGC_FILE_CONTENT,
# 1 if skipped (missing, empty, symlinked, non-regular, or not owned by EUID).
# Exits non-zero on unexpected open/read or invalid JSON errors.
read_legacy_notify_state() {
  local dir="$1"
  local content rc=0
  FGC_FILE_CONTENT=""
  content=$(python3 - "$dir" "$read_skipped" <<'PY'
import errno
import json
import os
import stat
import sys

state_dir = sys.argv[1]
skip = int(sys.argv[2])
expected_uid = os.geteuid()

try:
    dir_fd = os.open(state_dir, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
except OSError as exc:
    if exc.errno in (errno.ENOENT, errno.ELOOP, errno.ENOTDIR):
        sys.exit(skip)
    print(f"Cannot open legacy state directory {state_dir}: {exc.strerror}", file=sys.stderr)
    sys.exit(1)

try:
    try:
        fd = os.open(
            "notify-state.json",
            os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
            dir_fd=dir_fd,
        )
    except OSError as exc:
        if exc.errno in (errno.ENOENT, errno.ELOOP, errno.ENOTDIR, errno.ENXIO):
            sys.exit(skip)
        print(f"Cannot open legacy notify-state.json: {exc.strerror}", file=sys.stderr)
        sys.exit(1)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_size == 0:
            sys.exit(skip)
        if st.st_uid != expected_uid or st.st_nlink != 1:
            sys.exit(skip)
        with os.fdopen(fd, "rb") as fh:
            fd = -1
            raw = fh.read()
    finally:
        if fd >= 0:
            os.close(fd)
finally:
    os.close(dir_fd)

try:
    data = json.loads(raw.decode("utf-8"))
except (UnicodeDecodeError, json.JSONDecodeError) as exc:
    print(f"Invalid legacy notify-state.json: {exc}", file=sys.stderr)
    sys.exit(1)

if not isinstance(data, dict) or not all(
    isinstance(k, str) and isinstance(v, str) for k, v in data.items()
):
    print(
        "Invalid legacy notify-state.json: expected JSON object with string values",
        file=sys.stderr,
    )
    sys.exit(1)

sys.stdout.write(json.dumps(data))
PY
  ) || rc=$?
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
  if read_legacy_notify_state "$state"; then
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
      recovery_env="FGC_ENABLE_VNC=1"
      if [ "$store" = "gog" ]; then
        recovery_env+=" and SHOW=1"
      fi
      recovery="rerun with $recovery_env, tunnel ssh -N -L 5900:127.0.0.1:5900 pi, and connect a VNC viewer."
      if grep -Eq 'Not signed in anymore|GOG: saved session expired; headed login required[.]' <<<"$FGC_FILE_CONTENT"; then
        lines+=("$store needs login: $recovery")
      fi
      if grep -qi "captcha" <<<"$FGC_FILE_CONTENT"; then
        lines+=("$store encountered a captcha: $recovery")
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
