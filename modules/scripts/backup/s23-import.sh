#!/usr/bin/env bash
# Import only the latest dated native export per app. Do not mirror deletions.
set -euo pipefail
umask 077
export TZ=UTC
source_dir=gd-crypt:S23-Exports
target="$HOME/Documents/PhoneBackup"
[[ -d "$HOME/Documents" && ! -L "$HOME/Documents" && ! -L "$target" ]]

# Check the full listing before copying anything. Never log arbitrary remote names.
exports=$(rclone lsjson "$source_dir" --recursive --files-only --no-mimetype --log-level EMERGENCY |
  jq -er '
    def permitted:
      test("\\Atasks/auto[.][0-9]{8}T[0-9]{4}[.]json\\z") or
      test("\\Aobtainium/obtainium-export(ación)?-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}[.][0-9]{3}([0-9]{3})?-auto[.]json\\z");
    def capture_digits: .Path | gsub("[^0-9]"; "");
    if any(.[];
      (.Path | permitted | not)
      or .Size <= 0 or .Size > 8388608)
    then error("unexpected S23 export name or size") else . end
    | ["tasks", "obtainium"][] as $app
    | map(select(.Path | startswith($app + "/")))
    | max_by(capture_digits)
    | if . == null then error("missing " + $app + " export") else . end
    # Names use phone-local time. Allow UTC+14 plus five minutes of drift.
    | if (capture_digits | .[:12]) > (now + 14*3600 + 300 | strftime("%Y%m%d%H%M"))
      then error("future " + $app + " export") else . end
    | [.Path, .Size] | @tsv')

# Validate both before publishing. Stage outside Documents on the same home
# filesystem so a new name can be linked atomically without overwriting it.
stage=$(mktemp -d "$HOME/.s23-import.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
while IFS=$'\t' read -r path size; do
  app=${path%%/*}
  file="$stage/$app"
  [[ ! -L "$target/$app" && ! -L "$target/$path" ]]
  rclone copyto "$source_dir/$path" "$file" --max-transfer 8M --log-level EMERGENCY
  [[ $(stat -c %s "$file") == "$size" ]]
  if ! jq -es --arg app "$app" '
    length == 1 and (.[0] |
      if $app == "tasks" then
        (.data.tasks | type == "array") and (.timestamp | type == "number")
        and ((now - .timestamp / 1000) | . >= -300 and . <= 172800)
      else
        (.apps | type == "array") and .settings == null
        and all(.apps[]; (.additionalSettings // "{}" | fromjson |
          keys | all(endswith("-creds") | not)))
      end)' "$file" >/dev/null 2>&1; then
    echo "Invalid or stale $app export" >&2
    exit 1
  fi
  if [[ -e "$target/$path" ]]; then
    cmp -s "$file" "$target/$path" || { echo "Changed $app export under an existing name" >&2; exit 1; }
  fi
done <<< "$exports"

while IFS=$'\t' read -r path _; do
  app=${path%%/*}
  mkdir -p "$target/$app"
  [[ -e "$target/$path" ]] || ln -T "$stage/$app" "$target/$path"
  printf 'Verified %s\n' "$path"
done <<< "$exports"
