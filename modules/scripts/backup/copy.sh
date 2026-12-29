#!/usr/bin/env bash
set -euo pipefail

host=$1
source_repo=$2
destination=$3
restic=(restic --no-cache --limit-upload 4096 --limit-download 4096)
target=("${restic[@]}" -r "$destination" --password-file "$CREDENTIALS_DIRECTORY/claro")
source_password="$CREDENTIALS_DIRECTORY/drive"
# Group by host because optional paths vary. Never fall back to an untagged snapshot.
latest=(snapshots --json --host "$host" --tag fleet-complete --group-by host --latest 1)
snapshot=$("${restic[@]}" --no-lock -r "$source_repo" --password-file "$source_password" "${latest[@]}" |
    jq -ce '.[0].snapshots[0] | select(.tags == ["fleet-complete"] and (.id | test("^[0-9a-f]{64}$")))')
id=$(jq -r .id <<<"$snapshot")
captured=$(date -d "$(jq -r .time <<<"$snapshot")" +%s)
age=$(( $(date +%s) - captured ))
if (( age < 0 || age > 36*3600 )); then
    echo "$host: refused stale or future Drive snapshot $id" >&2
    exit 1
fi

# --no-lock applies to the read-only source of copy. The destination still locks.
"${target[@]}" copy --no-lock --from-repo "$source_repo" --from-password-file "$source_password" "$id"
# Both tag and copy rewrite IDs. Reject skipped copies and a newer destination.
"${target[@]}" "${latest[@]}" | jq -er --argjson src "$snapshot" '
    def identity: [(.original // .id), .tree, .time, .hostname, .tags];
    .[0].snapshots[0] | select(identity == ($src | identity)) | .id'
"${target[@]}" check --read-data-subset=5%
echo "$captured" > "$STATE_DIRECTORY/$host.new"
mv "$STATE_DIRECTORY/$host.new" "$STATE_DIRECTORY/$host"
"${target[@]}" forget --host "$host" --tag fleet-complete --group-by host,tags --keep-last 2 --keep-tag pre-migration --prune
