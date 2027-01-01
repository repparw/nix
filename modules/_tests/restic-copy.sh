#!/usr/bin/env bash
set -euo pipefail
cd "$(mktemp -d)"
export CREDENTIALS_DIRECTORY=$PWD STATE_DIRECTORY=$PWD RESTIC_CACHE_DIR=$PWD/cache
echo first-key > drive
echo second-key > claro
export RESTIC_REPOSITORY=src RESTIC_PASSWORD_FILE=$PWD/drive
copy=(bash "$1" pi src dst)
target() { restic -r dst --password-file claro "$@"; }
reject() {
    if "$@"; then echo "unexpected success: $*" >&2; exit 1; fi
}
# Use the producer's actual tags and post-start hook.
export TZ=UTC
yesterday=$(date -d yesterday +%F)
capture() {
    export INVOCATION_ID=$1
    local time=$2 command=$3
    shift 3
    echo "$INVOCATION_ID" > data
    printf '{"app":["%s"]}\n' "$command" > exports.json
    python3 "$PREPARE" exports.json report.json
    if [[ $INVOCATION_ID == malformed ]]; then echo '{"status":"complete"}' >>report.json; fi
    local placeholder="\${INVOCATION_ID}"
    restic backup --host pi --time "$time" "${PENDING_TAG/$placeholder/$INVOCATION_ID}" data report.json "$@"
    if [[ $INVOCATION_ID == first ]]; then
        cp report.json saved
        echo >>report.json
        reject bash -e "$POST_BACKUP"
        mv saved report.json
    fi
    if [[ $command == true ]]; then bash -e "$POST_BACKUP"; else reject bash -e "$POST_BACKUP"; fi
}
check_stamp() { test "$(cat pi)" = "$(date -d "$yesterday $1" +%s)"; }
latest() { restic snapshots --json --tag fleet-complete | jq -er 'max_by(.time).id'; }
restic init
echo legacy > data
restic backup --host pi --time "$(date -d '4 days ago' +%F) 00:00:00" data
old_day=$(date -d '3 days ago' +%F)
# Restic also keeps the oldest snapshot until the daily window fills.
capture baseline "$old_day 00:00:00" true
baseline=$(latest)
capture retry "$old_day 00:30:00" true
retry=$(latest)
capture old "$old_day 01:00:00" true
old=$(latest)
target init --from-repo src --from-password-file drive --copy-chunker-params
reject "${copy[@]}"
test ! -e pi
capture protected "$old_day 02:00:00" false --tag pre-migration
capture malformed "$old_day 04:00:00" false
capture first "$yesterday 23:00:00" true
reject bash -e "$POST_BACKUP" # No matching invocation left to promote.
restic snapshots --json | jq -e '
    any(.tags == null or .tags == []) and any(.tags[]? == "pre-migration") and
    ([.[] | select(.tags[]? == "fleet-incomplete")] | length == 2)'
restic snapshots --json | jq -e --arg id "$retry" 'all(.id != $id)'
restic dump "$old" /report.json | jq -e '.status == "complete"'
reject bash "$1" pi src missing
test ! -e missing
"${copy[@]}"
check_stamp 23:00:00
first=$(latest)
replica=$(target snapshots --json | jq -er '.[0].id')
capture second "$yesterday 23:10:00" true
restic snapshots --json | jq -e --arg id "$first" 'any(.id == $id)'
mv src unavailable
reject "${copy[@]}"
target restore "$replica" --verify --target isolated
grep -Fx first isolated/data
mv unavailable src
chmod 500 dst/data dst/data/*
reject "${copy[@]}"
chmod 700 dst/data dst/data/*
check_stamp 23:00:00
target snapshots --json | jq -e --arg id "$replica" 'map(.id) == [$id]'
"${copy[@]}"
check_stamp 23:10:00
capture third "$yesterday 23:20:00" true
restic snapshots --json | jq -e --arg first "$first" --arg old "$old" 'any(.id == $first) and any(.id == $old)'
echo partial > data
touch denied
chmod 000 denied
if restic backup --host pi --tag fleet-incomplete,run-exit3 data denied; then exit 1; else test $? = 3; fi
restic backup --host pi --tag fleet-incomplete,run-interrupted data
restic list snapshots | sort > before-stdin
reject restic backup --host pi --stdin-from-command -- bash -c 'echo fragment; exit 1'
restic list snapshots | sort | cmp - before-stdin
restic snapshots --json | jq -e 'any(.tags[]? == "run-exit3")'
# The older checkpoint has never been copied. A newer capture is already ready.
restic tag --add pre-migration --add schema-192 "$old"
# An earlier same-day replica is superseded by the protected checkpoint.
target copy --from-repo src --from-password-file drive "$baseline"
target backup --host pi --time "$old_day 00:30:00" --tag fleet-complete data
"${copy[@]}"
check_stamp 23:20:00
target snapshots --json | jq -e --arg id "$replica" 'length == 5 and any(.id == $id) and all(.tags | index("fleet-complete"))'
# Protect all five Drive captures, then retry without losing the original snapshots.
restic tag --add pre-migration --tag fleet-complete
"${copy[@]}"
"${copy[@]}"
check_stamp 23:20:00
for repo in src dst; do
    if [[ $repo == src ]]; then key=drive; other=dst; else key=claro; other=src; fi
    mv "$other" offline
    cmd=(restic -r "$repo" --password-file "$key")
    id=$("${cmd[@]}" snapshots --tag fleet-complete --json | jq -er 'max_by(.time).id')
    "${cmd[@]}" restore --verify "$id" --target "restore-$repo"
    grep -Fx third "restore-$repo/data"
    old=$("${cmd[@]}" snapshots --tag fleet-complete,pre-migration,schema-192 --json | jq -er 'select(length == 1) | .[0].id')
    "${cmd[@]}" restore --verify "$old" --target "old-$repo"
    grep -Fx old "old-$repo/data"
    "${cmd[@]}" snapshots --tag fleet-complete,pre-migration --json | jq -e 'length == 5'
    mv offline "$other"
done

# A descriptive label is fine, but a partial promotion must fail closed.
for tag in fleet-incomplete run-unfinished; do
    restic tag --add "$tag" "$(latest)"
    reject "${copy[@]}"
    restic tag --remove "$tag" "$(latest)"
done
