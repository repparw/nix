#!/usr/bin/env bash
set -euo pipefail
script=$1
cd "$(mktemp -d)"
export CREDENTIALS_DIRECTORY=$PWD STATE_DIRECTORY=$PWD RESTIC_CACHE_DIR=$PWD/cache
echo first-key > drive
echo second-key > claro
src=(restic -r src --password-file drive)
dst=(restic -r dst --password-file claro)
copy=(bash "$script" pi src dst)
reject() {
    if "$@"; then echo "unexpected success: $*" >&2; exit 1; fi
}
capture() {
    echo "$1" > data
    "${src[@]}" backup --host pi --time "$(date -d "$1 ago" '+%F %T')" --tag pending data
    "${src[@]}" tag --tag pending --remove pending --add fleet-complete
}
"${src[@]}" init
capture "48 hours"
reject "${copy[@]}"
test ! -e dst
"${dst[@]}" init --from-repo src --from-password-file drive --copy-chunker-params
reject "${copy[@]}"
test ! -e pi
capture "3 hours"
reject bash "$script" pi src missing
test ! -e missing
"${copy[@]}"
cp pi first
old=$("${dst[@]}" snapshots --json | jq -er '.[0].id')
capture "2 hours"
mv src unavailable
reject "${copy[@]}"
"${dst[@]}" restore "$old" --verify --target isolated
grep -Fx '3 hours' isolated/data
mv unavailable src
# Deny pack writes while the destination remains readable.
chmod 500 dst/data dst/data/*
reject "${copy[@]}"
chmod 700 dst/data dst/data/*
cmp first pi
"${dst[@]}" snapshots --json | jq -e --arg id "$old" 'map(.id) == [$id]'
"${copy[@]}"
capture "1 hour"
echo partial > data
touch denied
chmod 000 denied
if "${src[@]}" backup --host pi --tag fleet-incomplete,run-exit3 data denied; then exit 1; else test $? = 3; fi
"${src[@]}" backup --host pi --tag fleet-incomplete,run-interrupted data
reject "${src[@]}" backup --host pi --stdin-from-command -- bash -c 'echo fragment; exit 1'
"${src[@]}" snapshots --json | jq -e 'length == 6'
"${copy[@]}"
"${copy[@]}"
"${dst[@]}" snapshots --json | jq -e --arg id "$old" 'length == 2 and all(.id != $id and .tags == ["fleet-complete"])'
# A checkpoint can be protected after its first copy, with the same capture time.
good=$("${src[@]}" snapshots --json --tag fleet-complete | jq -er 'max_by(.time).id')
"${src[@]}" tag --add pre-migration "$good"
"${copy[@]}"
"${copy[@]}"
"${dst[@]}" snapshots --json --tag fleet-complete,pre-migration | jq -e 'length == 1'
for repo in src dst; do
    if [[ $repo == src ]]; then key=drive; other=dst; else key=claro; other=src; fi
    mv "$other" offline
    cmd=(restic -r "$repo" --password-file "$key")
    id=$("${cmd[@]}" snapshots --tag fleet-complete --json | jq -er 'max_by(.time).id')
    "${cmd[@]}" restore --verify "$id" --target "restore-$repo"
    grep -Fx '1 hour' "restore-$repo/data"
    mv offline "$other"
done
