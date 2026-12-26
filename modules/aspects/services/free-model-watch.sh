# shellcheck shell=bash
# comm and sort must use the same order even when the service inherits a different locale.
export LC_ALL=C

state_dir="${STATE_DIRECTORY:-/var/lib/free-model-watch}"
mkdir -p "$state_dir"

# T3 refreshes the catalog independently of the provider health timestamp.
# Read the user-owned cache with the user's permissions.
cache="${T3_OPENCODE_CACHE:-/home/repparw/.t3/caches/opencode.json}"
opencode_gid=$(id -g repparw)
if ! current=$(timeout 20 setpriv --reuid=repparw --regid="$opencode_gid" --init-groups -- \
  jq -ser '
    select(length == 1) | .[0]
    | select(
        .instanceId == "opencode"
        and .status == "ready"
        and .enabled == true
        and (.modelsIncomplete | not)
        and (.modelsRetained | not)
      )
    | .models
    | select(type == "array" and length > 0)
    | map(.slug)
    | select(all(.[]; type == "string" and test("^[^/[:space:]]+/[^[:space:]]+\\z")))
    | map(select(sub("^[^/]+/"; "") | contains("free")))
    | unique | join("\n")
  ' "$cache"); then
  echo "free-model-watch: T3 OpenCode cache unavailable or not ready; keeping the previous snapshot" >&2
  exit 0
fi

lines() {
  if [ -n "$1" ]; then
    printf '%s\n' "$1"
  fi
}

state_file="$state_dir/instance-free.list"
tmp_state=""
trap 'if [ -n "$tmp_state" ]; then rm -f "$tmp_state"; fi' EXIT

write_snapshot() {
  tmp_state=$(mktemp "$state_dir/.instance-free.XXXXXX")
  lines "$1" > "$tmp_state"
  mv "$tmp_state" "$state_file"
  tmp_state=""
}

compact() {
  sed -n '1,8p' | tr '\n' ' ' |
    sed 's/[[:space:]]*$//; s/[[:space:]]\{1,\}/, /g' | cut -c 1-400
}

if [ ! -f "$state_file" ]; then
  write_snapshot "$current"
  echo "free-model-watch: instance-free baseline recorded ($(wc -l < "$state_file") models)"
  exit 0
fi

previous=$(sed '/^[[:space:]]*$/d' "$state_file" | sort -u)
added=$(comm -13 <(lines "$previous") <(lines "$current"))
removed=$(comm -23 <(lines "$previous") <(lines "$current"))
if [ -z "$added" ] && [ -z "$removed" ]; then
  echo "free-model-watch: no free-model catalog change"
  exit 0
fi

summary="• instance-free:"
if [ -n "$added" ]; then
  summary="$summary new: $(printf '%s\n' "$added" | compact)"
fi
if [ -n "$removed" ]; then
  if [ -n "$added" ]; then
    summary="$summary;"
  fi
  summary="$summary gone: $(printf '%s\n' "$removed" | compact)"
fi

if [ -f "$state_dir/.free-models.msgid" ]; then
  previous_mid=$(cat "$state_dir/.free-models.msgid")
  if discord-notify delete "$previous_mid"; then
    rm -f "$state_dir/.free-models.msgid"
  fi
fi

if ! mid=$(discord-notify post ":eyes: free-model catalog changed on $HOSTNAME"$'\n'"$summary") || [ -z "$mid" ]; then
  echo "free-model-watch: announcing the catalog change failed; snapshots kept" >&2
  exit 1
fi

write_snapshot "$current"
printf '%s\n' "$mid" > "$state_dir/.free-models.msgid"
echo "free-model-watch: catalog change posted ($mid)"

exit 0
