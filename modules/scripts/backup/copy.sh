#!/usr/bin/env bash
set -euo pipefail

host=$1
source_repo=$2
destination=$3
restic=(restic --retry-lock=30m --limit-upload 4096 --limit-download 4096)
target=("${restic[@]}" -r "$destination" --password-file "$CREDENTIALS_DIRECTORY/claro")
source_password="$CREDENTIALS_DIRECTORY/drive"
drive=("${restic[@]}" -r "$source_repo" --password-file "$source_password")
# SIGKILL can strand locks on either side. Only remove locks Restic detects as stale.
"${drive[@]}" unlock
"${target[@]}" unlock
# Group by host because optional paths vary. Never fall back to an untagged snapshot.
verified=(snapshots --json --host "$host" --tag fleet-complete)
latest=$("${drive[@]}" "${verified[@]}" --group-by host --latest 1 | jq -ce '.[0].snapshots[0]')
captured=$(date -d "$(jq -r .time <<<"$latest")" +%s)
age=$(( $(date +%s) - captured ))
if (( age < 0 || age > 36*3600 )); then
    echo "$host: refused stale or future Drive snapshot $(jq -r .id <<<"$latest")" >&2
    exit 1
fi

# A protected checkpoint may already be older than the latest capture at first copy.
snapshots=$("${drive[@]}" snapshots --json --host "$host" --tag fleet-complete,pre-migration |
    jq -ce --argjson latest "$latest" '
        [$latest, (.[] | select(.id != $latest.id))]
        | select(all(.[];
            (.id | test("^[0-9a-f]{64}$")) and
            (.tags | index("fleet-complete")) and
            all(.tags[]; . != "fleet-incomplete" and (startswith("run-") | not))))')
ids=$(jq -er '.[].id' <<<"$snapshots")
mapfile -t ids <<<"$ids"
"${target[@]}" copy --from-repo "$source_repo" --from-password-file "$source_password" "${ids[@]}"
# Both tag and copy rewrite IDs. Reject skipped copies and a newer destination.
"${target[@]}" "${verified[@]}" | jq -e --argjson src "$snapshots" '
    def identity: [(.original // .id), .tree, .time, .hostname, .tags];
    # Protecting an already copied capture creates a second snapshot at the same time.
    max_by(.time).time == $src[0].time and (($src | map(identity)) - map(identity) == [])'
"${target[@]}" check --read-data-subset=5%
"${target[@]}" forget --host "$host" --tag fleet-complete --group-by host --keep-tag pre-migration \
    --keep-within 1d --keep-daily 7 --keep-weekly 2 --prune
echo "$captured" > "$STATE_DIRECTORY/$host.new"
mv "$STATE_DIRECTORY/$host.new" "$STATE_DIRECTORY/$host"
