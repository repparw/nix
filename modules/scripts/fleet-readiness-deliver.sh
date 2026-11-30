# shellcheck shell=bash

state="${FLEET_UPDATE_STATE:-/var/lib/auto-update}"
outbox="$state/readiness-events"
[ -d "$outbox" ] || exit 0
exec 9>"$outbox/.delivery.lock"
flock -n 9 || exit 0

while IFS= read -r entry; do
  [ -f "$entry" ] || continue
  jq -e '.schema_version == 1 and .kind == "readiness"
    and (.watcher | type == "string" and length > 0)
    and (.status == "ready" or .status == "waiting")
    and (.message | type == "string" and length > 0)' "$entry" >/dev/null 2>&1 || continue
  if [ "$(jq -r '.watcher' "$entry")" = sonarr-jellyfin ]; then
    rm -f "$entry" "$entry.posted"
    continue
  fi
  message=$(jq -r '.message' "$entry")
  ack="$entry.posted"
  if [ -f "$ack" ]; then
    :
  elif [ ! -f "$entry" ]; then
    continue
  elif discord-notify post "$message" >/dev/null 2>&1; then
    : >"$ack" || continue
  else
    continue
  fi
  rm -f "$entry" "$ack"
done < <(
  for pending in "$outbox"/*.json; do
    [ -f "$pending" ] || continue
    ts=$(jq -r '.timestamp_us // empty' "$pending" 2>/dev/null || true)
    [[ "$ts" =~ ^[0-9]+$ ]] || continue
    printf '%020d\t%s\n' "$ts" "$pending"
  done | sort -k1,1n | cut -f2-
)
