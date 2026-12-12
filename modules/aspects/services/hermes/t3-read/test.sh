#!/usr/bin/env bash
set -euo pipefail
umask 077
here=$(cd "$(dirname "$0")" && pwd)
d=$(mktemp -d "${XDG_RUNTIME_DIR:?}/hermes-t3.XXXXXXXX")
trap 'rm -rf "$d"' EXIT
cd "$d"
for k in client host other; do
  ssh-keygen -q -t ecdsa -b 384 -N '' -f "$k"
done
bash "$here/prepare.sh" client.pub out
prefix='restrict,command="/run/current-system/sw/bin/runuser -u repparw -- /home/repparw/.local/libexec/hermes-t3-read"'
[[ $(<out/authorized_key) == "$prefix ecdsa-sha2-nistp384 "* ]]
cmp "$here/hermes-t3-read" out/hermes-t3-read
cut -d' ' -f2- out/t3-alpha_p384_known_hosts | cmp - <(cat "$here"/../../../ssh-hosts/alpha-{p384,hybrid}.pub)
if bash "$here/prepare.sh" "$here/../../../ssh-hosts/alpha-p384.pub" reused 2>/dev/null; then exit 1; fi
cat client.pub other.pub > multiple.pub
if bash "$here/prepare.sh" multiple.pub unsafe; then exit 1; fi

# Run sshd as the current user with a fake T3 executable and no listening port.
printf '#!/bin/sh\nprintf "%%s\\n" "$*"\n' > t3
chmod 0700 t3
sed "s|^T3=.*|T3=$d/t3|" out/hermes-t3-read > handler
chmod 0700 handler
sed "s|command=\"[^\"]*\"|command=\"$d/handler\"|" out/authorized_key > authorized
cat > sshd_config <<CFG
HostKey $d/host
AuthorizedKeysFile $d/authorized
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
LogLevel ERROR
CFG
awk '{print "fixture",$1,$2}' host.pub > known
ssh_args=(-F /dev/null -S none -o "ProxyCommand=/run/current-system/sw/bin/sshd -i -q -f $d/sshd_config"
  -o UserKnownHostsFile="$d/known" -o StrictHostKeyChecking=yes -o UpdateHostKeys=no
  -o IdentityAgent=none -o IdentitiesOnly=yes -o BatchMode=yes -i "$d/client")
# Send the raw request to exercise SSH_ORIGINAL_COMMAND, including invalid input.
# shellcheck disable=SC2029
request() { ssh "${ssh_args[@]}" fixture "$*"; }
uuid=12345678-1234-1234-1234-123456789abc
[[ $(request version) == --version ]]
[[ $(request list) == 'thread list --project /home/repparw/Projects/nix --json' ]]
[[ $(request show "$uuid" 100) == "thread show $uuid --messages 100 --json" ]]
for bad in 'version; id' 'send' "show $uuid 0" "show $uuid 101" 'show invalid 1' ''; do
  rc=0
  request "$bad" </dev/null >log 2>&1 || rc=$?
  [[ $rc == 64 ]]
done
if ssh "${ssh_args[@]}" -W 127.0.0.1:1 fixture >log 2>&1; then exit 1; fi
grep -qi 'administratively prohibited' log
if ssh "${ssh_args[@]}" -tt fixture version >log 2>&1; then exit 1; fi
grep -qi 'PTY allocation request failed' log
echo 'Hermes restricted SSH checks passed'

target=$(awk 'NR==1 {print $1}' out/t3-alpha_p384_known_hosts)
sed -e "s|/var/lib/hermes/.hermes/keys/t3-alpha_p384_known_hosts|$d/pins|g" \
  -e "s|/var/lib/hermes/.hermes/keys/t3-alpha_p384|$d/client|" \
  -e "s|root@$target|$(id -un)@$target|" \
  -e "s|-F /dev/null|-F /dev/null -o 'ProxyCommand=/run/current-system/sw/bin/sshd -i -q -f $d/sshd_config'|" \
  out/read-p384.sh > client.sh
awk -v host="$target" '{print host,$1,$2}' host.pub > pins
[[ $(bash client.sh version) == --version ]]
cp out/t3-alpha_p384_known_hosts pins
if bash client.sh version >log 2>&1; then exit 1; fi
grep -q 'Host key verification failed' log
echo 'Hermes client accepted the fixture pin and refused the same server with Alpha pins'
