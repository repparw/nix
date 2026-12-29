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
      test("\\Aobtainium/[a-zA-Z0-9-]+-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}[.][0-9]{3,6}-auto[.]json\\z");
    if any(.[];
      (.Path | permitted | not)
      or .Size <= 0 or .Size > 8388608)
    then error("unexpected S23 export name or size") else . end
    | ["tasks", "obtainium"][] as $app
    | map(select(.Path | startswith($app + "/"))) | max_by(.ModTime)
    | if . == null then error("missing " + $app + " export") else . end
    | [.Path, .ModTime, .Size] | @tsv')

stale=0
while IFS=$'\t' read -r path modified size; do
  app=${path%%/*}
  [[ ! -L "$target/$app" && ! -L "$target/$path" ]]
  printf '%s export modified %s\n' "$app" "$modified"
  age=$(( $(date +%s) - $(date -d "$modified" +%s) ))
  # Obtainium writes only on change. Tasks should write every day.
  if (( age < -300 )) || [[ $app == tasks && $age -gt 172800 ]]; then
    echo "$app export timestamp needs attention" >&2
    stale=1
  fi
  rclone copyto "$source_dir/$path" "$target/$path" --immutable --max-transfer 8M --log-level EMERGENCY
  [[ -f "$target/$path" && $(stat -c %s "$target/$path") == "$size" ]]
done <<< "$exports"
exit "$stale"
