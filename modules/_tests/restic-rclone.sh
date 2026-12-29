#!/usr/bin/env bash
# Synthetic provider ACLs. Only the fixture owner sees the local parent.
set -euo pipefail
script=$1
cd "$(mktemp -d)"
export CREDENTIALS_DIRECTORY=$PWD STATE_DIRECTORY=$PWD RESTIC_CACHE_DIR=$PWD/cache
export RCLONE_CONFIG=$PWD/viewer.conf
mkdir -p account/backups account/sibling claro-root
echo hidden > account/sibling/canary
echo source-key > drive
echo destination-key > claro
touch "$RCLONE_CONFIG"
servers=()
cleanup() {
    if [[ -n ${pid:-} ]]; then kill -CONT "$pid" || true; kill "$pid" || true; fi
    kill "${servers[@]}" || true
}
trap cleanup EXIT
serve() {
    local name=$1 root=$2 url
    shift 2
    rclone serve webdav "$root" --addr 127.0.0.1:0 --user "$name" --pass fixture "$@" 2>"$name.log" &
    servers+=("$!")
    for _ in {1..100}; do
        url=$(grep -Eo 'http://127.0.0.1:[0-9]+/' "$name.log" || true)
        [[ -z $url ]] || break
        sleep .05
    done
    test -n "$url"
    cat >>"$RCLONE_CONFIG" <<CONF
[$name]
type = webdav
url = $url
user = $name
pass = $(rclone obscure fixture)
vendor = other
CONF
}
serve viewer account/backups --read-only
serve claro claro-root
secret=$(rclone obscure crypt-fixture)
cat > owner.conf <<CONF
[gd-crypt]
type = crypt
remote = $PWD/account/backups
password = $secret
CONF
cat >>"$RCLONE_CONFIG" <<CONF
[gd-crypt]
type = crypt
remote = viewer:
password = $secret
CONF
src=rclone:gd-crypt:restic/pi
dst=rclone:claro:restic-v2/pi
owner() { RCLONE_CONFIG=$PWD/owner.conf restic -r "$src" --password-file drive -o "rclone.program=$(command -v rclone)" -o rclone.connections=2 "$@"; }
target=(restic -r "$dst" --password-file claro)
owner init
dd if=/dev/urandom of=data bs=1M count=2 status=none
owner backup --host pi --tag fleet-complete data
id=$(owner snapshots --json | jq -er '.[0].id')
echo readable > account/backups/probe
rclone cat viewer:probe | cmp - account/backups/probe
rclone lsf viewer: | grep -Fx probe
deny() { if rclone --retries 1 --low-level-retries 1 "$@"; then exit 1; fi; }
deny copyto data viewer:write
deny copyto --ignore-times data viewer:probe
deny deletefile viewer:probe
deny cat viewer:sibling/canary
deny cat viewer:../sibling/canary
grep -Fx readable account/backups/probe
test ! -e account/backups/write
rclone lsf gd-crypt:restic/pi/locks >before
test ! -s before
from=(--no-lock --from-repo "$src" --from-password-file drive)
"${target[@]}" init "${from[@]}" --copy-chunker-params
# Freeze the actual copy after it publishes its destination lock.
"${target[@]}" copy "${from[@]}" "$id" --limit-upload 256 &
pid=$!
for _ in {1..300}; do
    if find claro-root -path '*/locks/*' -type f | grep -Eq '/[0-9a-f]{64}$'; then break; fi
    sleep .05
done
kill -STOP "$pid"
rclone lsf gd-crypt:restic/pi/locks | cmp - before
"${target[@]}" list locks | grep -E '^[0-9a-f]{64}$'
if "${target[@]}" prune --dry-run; then exit 1; else test $? = 11; fi
kill -CONT "$pid"
wait "$pid"
unset pid
bash "$script" pi "$src" "$dst"
kill "${servers[0]}"
wait "${servers[0]}" || true
servers=("${servers[1]}")
restored=$("${target[@]}" snapshots --json | jq -er --arg id "$id" 'select(length == 1 and .[0].original == $id) | .[0].id')
"${target[@]}" restore --verify "$restored" --target recovered
cmp data recovered/data
