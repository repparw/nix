#!/usr/bin/env bash
# Run only in the isolated NixOS VM, with its own sshd and local repositories.
set -euo pipefail
test -f /etc/phone-test-vm
trap 'echo "failed at line $LINENO" >&2' ERR
mkdir -m 700 /client
echo unaffected > /var/lib/unrelated-fixture
cd /client
bash "$1" 127.0.0.1 /etc/ssh/ssh_host_ecdsa_key.pub /client/phone-profile
install -m644 phone-profile/upload.pub /run/phone.pub
head -c 32 /dev/urandom | base64 >/run/restic-password
inbox=/srv/phone/s23/incoming
client=(rclone --config /client/phone-profile/rclone.conf --retries 1 --low-level-retries 1)
login=(ssh -F /dev/null -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=phone-profile/known_hosts -i phone-profile/upload phone-backup@127.0.0.1)
reject() {
  if "$@" > /tmp/rejected 2>&1; then
    echo "unexpected success at line ${BASH_LINENO[0]}: $*" >&2
    exit 1
  fi
}

# Establish a known working path before checking negative controls.
mkdir source
printf '{"demo":"pilot-one"}\n' >source/state.json
cp source/state.json first
"${client[@]}" copy source s23:
"${client[@]}" cat s23:state.json | cmp first -
test -z "$(find "$inbox" -name state.json)"
if grep -arF pilot-one "$inbox"; then exit 1; else test "$?" = 1; fi
ssh-keygen -q -t ecdsa -b 384 -N '' -f wrong
{ printf '127.0.0.1 '; cat wrong.pub; } >wrong-host
reject "${client[@]}" lsf s23: --sftp-known-hosts-file /client/wrong-host
grep -Ei 'key mismatch|host key|knownhosts' /tmp/rejected
reject "${client[@]}" lsf s23: --sftp-key-file /client/wrong
grep -Ei 'authenticat|permission denied' /tmp/rejected
reject "${login[@]}" 'touch /incoming/shell'
test ! -e "$inbox/shell"
reject timeout 8 "${login[@]}" -o ExitOnForwardFailure=yes -N -R 0:127.0.0.1:22
grep -i 'forwarding failed' /tmp/rejected
reject "${client[@]}" cat pi:/etc/hostname
reject "${client[@]}" copyto first pi:/outside
batch=(sftp -b - -F /dev/null -o StrictHostKeyChecking=yes -o UserKnownHostsFile=phone-profile/known_hosts
  -i phone-profile/upload phone-backup@127.0.0.1)
reject "${batch[@]}" <<< "put first /incoming/../outside"
reject "${batch[@]}" <<< "chmod 755 /incoming"
reject "${batch[@]}" <<< "ln -s /etc/hostname /incoming/symlink"
test ! -L "$inbox/symlink"
test ! -e /srv/phone/s23/outside
reject fallocate -l 1G "$inbox/too-big"
grep -F 'No space left' /tmp/rejected
rm -f "$inbox/too-big"
test "$(stat -c %s /home/repparw/.phone-backup/s23.ext4)" = 1073741824

# A second run with no changes must preserve the existing encrypted inode.
stat -c '%i %z' "$inbox"/* >before
"${client[@]}" copy source s23:
stat -c '%i %z' "$inbox"/* | cmp before -
mkdir source/nested
echo fixture > source/nested/export.txt
"${client[@]}" copy source s23:
test ! -d "$inbox/nested"
# Also cover residual wire-level temp names, regardless of rclone version.
find "$inbox" -type d -exec touch {}/unfinished.partial \;
systemctl start restic-backups-offsite
export CREDENTIALS_DIRECTORY=/client/keys STATE_DIRECTORY=/client/replica
mkdir -m 700 "$CREDENTIALS_DIRECTORY" "$STATE_DIRECTORY"
cp /run/restic-password "$CREDENTIALS_DIRECTORY/drive"
head -c 32 /dev/urandom | base64 > "$CREDENTIALS_DIRECTORY/claro"
restic -r /var/lib/test-repo-claro --password-file "$CREDENTIALS_DIRECTORY/claro" init \
  --from-repo /var/lib/test-repo-offsite --from-password-file /run/restic-password --copy-chunker-params
copy=(bash "$2" "$(hostname)" /var/lib/test-repo-offsite /var/lib/test-repo-claro)
"${copy[@]}"
cp first second
sed -i 's/pilot-one/pilot-two/' second
touch -m -d '+10 seconds' second
cp -p second source/state.json
systemctl stop sshd
reject "${client[@]}" copy source s23:
grep -i 'connection refused' /tmp/rejected
systemctl start sshd

# Stop a real transfer before rename. The old file must still decrypt.
dd if=/dev/zero of=source/state.json bs=1M count=4 status=none
"${client[@]}" copy source s23: --bwlimit 128k &
pid=$!
for _ in {1..100}; do
  [[ $(find "$inbox" -maxdepth 1 -type f ! -name unfinished.partial | wc -l) -ge 2 ]] && break
  sleep 0.1
done
test "$(find "$inbox" -maxdepth 1 -type f ! -name unfinished.partial | wc -l)" -ge 2
kill -KILL "$pid"
wait "$pid" || test "$?" = 137
"${client[@]}" cat s23:state.json | cmp first -
# Replay the interrupted payload, then exhaust the filesystem mid-update.
"${client[@]}" copy source s23:
"${client[@]}" cat s23:state.json | cmp source/state.json -
free=$(df -B1 --output=avail "$inbox" | tail -1)
fallocate -l "$((free - 1048576))" "$inbox/fill"
truncate -s 8M source/state.json
reject "${client[@]}" copy source s23:
test "$(df -B1 --output=size "$inbox" | tail -1)" -le 1073741824
rm "$inbox/fill"
"${client[@]}" cat s23:state.json | cmp - <(head -c 4194304 source/state.json)
cp -p first source/state.json
"${client[@]}" copy source s23:
cp -p second source/state.json
"${client[@]}" copy source s23:
"${client[@]}" cat s23:state.json | cmp second -
rm source/state.json
"${client[@]}" copy source s23:
"${client[@]}" cat s23:state.json | cmp second -
systemctl start restic-backups-offsite
"${copy[@]}"

# Recover both revisions with only the offline crypt config and Restic access.
rm -rf phone-profile
systemctl stop sshd srv-phone.mount
for job in offsite claro; do
  if [[ $job == offsite ]]; then key=drive; else key=claro; fi
  export RESTIC_PASSWORD_FILE="$CREDENTIALS_DIRECTORY/$key"
  export RESTIC_REPOSITORY="/var/lib/test-repo-$job"
  restic check --read-data
  mapfile -t snapshots < <(restic snapshots --json | jq -r 'sort_by(.time)[] | .id')
  test "${#snapshots[@]}" -eq 2
  for index in 0 1; do
    restic dump "${snapshots[index]}" "/var/lib/backup-exports/offsite.json" | jq -e '.status == "complete"'
    target="/restore-$job-$index"
    restic restore --verify "${snapshots[index]}" --target "$target" --include /srv/phone/s23/incoming
    expected=first
    if [[ $index == 1 ]]; then expected=second; fi
    test -z "$(find "$target" -name '*.partial')"
    (cd "$target/srv/phone/s23" && rclone --config /client/recovery.conf copy s23: ./recovered)
    cmp "$expected" "$target/srv/phone/s23/recovered/state.json"
    cmp source/nested/export.txt "$target/srv/phone/s23/recovered/nested/export.txt"
  done
done

# With the backing volume absent, still capture unrelated Pi state and
# surface an incomplete export. Never prune the last working snapshot.
reject systemctl start restic-backups-offsite
reject mountpoint /srv/phone
jq -e '.exports.phone.status == "failed"' /var/lib/backup-exports/offsite.json
export RESTIC_PASSWORD_FILE=/run/restic-password RESTIC_REPOSITORY=/var/lib/test-repo-offsite
restic snapshots --json | jq -e 'length == 3'
restic dump latest /var/lib/unrelated-fixture | cmp /var/lib/unrelated-fixture -
