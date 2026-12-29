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
    chmod -R u+w account/backups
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
serve viewer account/backups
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
# The encrypted locks directory is the only writable subtree.
locks="account/backups/$(rclone --config owner.conf backend encode gd-crypt: restic/pi/locks)"
mkdir -p "$locks"
chmod -R a-w account/backups
chmod u+w "$locks"
rclone cat viewer:probe | cmp - account/backups/probe
rclone lsf viewer: | grep -Fx probe
deny() { if rclone --retries 1 --low-level-retries 1 "$@"; then exit 1; fi; }
deny copyto data viewer:write
deny copyto --ignore-times data viewer:probe
deny deletefile viewer:probe
deny copyto data gd-crypt:restic/pi/data/new
deny deletefile gd-crypt:restic/pi/config
deny cat viewer:sibling/canary
deny cat viewer:../sibling/canary
grep -Fx readable account/backups/probe
test ! -e account/backups/write
rclone lsf gd-crypt:restic/pi/locks >before
test ! -s before
from=(--from-repo "$src" --from-password-file drive)
"${target[@]}" init "${from[@]}" --copy-chunker-params
# Freeze the actual copy after it publishes its destination lock.
"${target[@]}" copy "${from[@]}" "$id" --limit-upload 256 &
pid=$!
for _ in {1..300}; do
    if find claro-root -path '*/locks/*' -type f | grep -Eq '/[0-9a-f]{64}$'; then break; fi
    sleep .05
done
kill -STOP "$pid"
for repo in src dst; do
    if [[ $repo == src ]]; then cmd=(owner); else cmd=("${target[@]}"); fi
    "${cmd[@]}" list locks | grep -E '^[0-9a-f]{64}$'
    if "${cmd[@]}" forget --prune --keep-last 1; then exit 1; else test $? = 11; fi
done
kill -KILL "$pid"
if wait "$pid"; then exit 1; fi
unset pid
owner list locks | grep -E '^[0-9a-f]{64}$'
"${target[@]}" list locks | grep -E '^[0-9a-f]{64}$'
"${target[@]}" snapshots --json | jq -e 'length == 0'
bash "$script" pi "$src" "$dst"
bash "$script" pi "$src" "$dst"
owner list locks | cmp - before
"${target[@]}" list locks | cmp - before
kill "${servers[0]}"
wait "${servers[0]}" || true
servers=("${servers[1]}")
restored=$("${target[@]}" snapshots --json | jq -er --arg id "$id" 'select(length == 1 and .[0].original == $id) | .[0].id')
"${target[@]}" restore --verify "$restored" --target recovered
cmp data recovered/data
