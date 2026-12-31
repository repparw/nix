#!/usr/bin/env bash
# Synthetic provider ACLs. Only the fixture owner sees the local parent.
set -euo pipefail
script=$1
cd "$(mktemp -d)"
export CREDENTIALS_DIRECTORY=$PWD STATE_DIRECTORY=$PWD RESTIC_CACHE_DIR=$PWD/cache
export RCLONE_CONFIG=$PWD/source.conf
mkdir -p account/backups account/sibling claro-root
echo hidden > account/sibling/canary
echo readable > account/backups/probe
echo source-key > drive
echo destination-key > claro
touch "$RCLONE_CONFIG"
servers=()
cleanup() {
    if [[ -n ${pid:-} ]]; then kill -CONT "$pid" || true; kill "$pid" || true; fi
    kill "${servers[@]}" || true
    chmod -R u+w account/backups
}
trap cleanup EXIT
serve() {
    local name=$1 root=$2 url
    rclone serve webdav "$root" --addr 127.0.0.1:0 --user "$name" --pass fixture 2>"$name.log" &
    servers+=("$!")
    for _ in {1..100}; do
        url=$(grep -Eo 'http://127.0.0.1:[0-9]+/' "$name.log" || true)
        [[ -z $url ]] || break
        sleep .05
    done
    test -n "$url"
    rclone config create "$name" webdav url "$url" user "$name" pass fixture vendor other --obscure --non-interactive >/dev/null
}
serve source account/backups
secret=$(rclone obscure crypt-fixture)
printf '[gd-crypt]\ntype = crypt\nremote = source:\npassword = %s\n' "$secret" >>"$RCLONE_CONFIG"
cp "$RCLONE_CONFIG" owner.conf
serve claro claro-root
src=rclone:gd-crypt:restic/pi
dst=rclone:claro:restic-v2/pi
owner() { RCLONE_CONFIG=$PWD/owner.conf restic -r "$src" --password-file drive -o "rclone.program=$(command -v rclone)" -o rclone.connections=2 "$@"; }
export RESTIC_REPOSITORY="$dst" RESTIC_PASSWORD_FILE=$PWD/claro
owner init
dd if=/dev/urandom of=data bs=1M count=2 status=none
owner backup --host pi --tag fleet-complete data
id=$(owner snapshots --json | jq -er '.[0].id')
# Each invocation uses the same source account. Neither config shares refresh writes.
locks="account/backups/$(rclone --config owner.conf backend encode gd-crypt: restic/pi/locks)"
mkdir -p "$locks"
rclone lsf gd-crypt:restic/pi/locks >before
test ! -s before
from=(--from-repo "$src" --from-password-file drive)
restic init "${from[@]}" --copy-chunker-params
freeze() {
    pid=$!
    for _ in {1..300}; do
        if [[ -n $(find "$1" -type f -size +0c -print -quit) ]]; then break; fi
        sleep .05
    done
    kill -STOP "$pid"
}
interrupt() {
    kill -KILL "$pid"
    if wait "$pid"; then exit 1; fi
    unset pid
}
# A killed producer leaves a reader lock. The copier can clear it once stale.
dd if=/dev/urandom of=fresh bs=1M count=2 status=none
RCLONE_CONFIG=$PWD/owner.conf restic -r "$src" --password-file drive backup --limit-upload 128 fresh &
freeze "$locks"
source_repo=(restic -r "$src" --password-file drive)
"${source_repo[@]}" unlock
owner list locks | grep -E '^[0-9a-f]{64}$'
interrupt
"${source_repo[@]}" unlock
owner list locks | cmp - before
# Restrict this fixture after capture to catch accidental source writes.
chmod -R a-w account/backups
chmod u+w "$locks"
rclone cat source:probe | cmp - account/backups/probe
rclone lsf source: | grep -Fx probe
deny() { if rclone --retries 1 --low-level-retries 1 "$@"; then exit 1; fi; }
deny copyto data source:write
deny copyto --ignore-times data source:probe
deny deletefile source:probe
deny copyto data gd-crypt:restic/pi/data/new
deny deletefile gd-crypt:restic/pi/config
deny cat source:sibling/canary
deny cat source:../sibling/canary
grep -Fx readable account/backups/probe
test ! -e account/backups/write
restic copy "${from[@]}" "$id" --limit-upload 256 &
freeze claro-root/restic-v2/pi/locks
for cmd in owner restic; do
    "$cmd" list locks | grep -E '^[0-9a-f]{64}$'
    if "$cmd" forget --prune --keep-last 1; then exit 1; else test $? = 11; fi
done
interrupt
for cmd in owner restic; do "$cmd" list locks | grep -E '^[0-9a-f]{64}$'; done
owner unlock
owner list locks | cmp - before
restic snapshots --json | jq -e 'length == 0'
bash "$script" pi "$src" "$dst"
bash "$script" pi "$src" "$dst"
owner list locks | cmp - before
restic list locks | cmp - before
kill "${servers[0]}"
wait "${servers[0]}" || true
servers=("${servers[1]}")
restored=$(restic snapshots --json | jq -er --arg id "$id" 'select(length == 1 and .[0].original == $id) | .[0].id')
restic restore --verify "$restored" --target recovered
cmp data recovered/data
