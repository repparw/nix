#!/run/current-system/sw/bin/bash
set -euo pipefail
if (( $# == 1 )) && [[ "$1" == list || "$1" == version ]]; then
  request=$1
elif (( $# == 3 )) && [[ "$1" == show && "$2" =~ ^[0-9a-f-]{36}$ && "$3" =~ ^[0-9]{1,3}$ ]]; then
  request="show $2 $3"
else
  printf '%s\n' 'Usage: read.sh list | version | show THREAD_UUID MESSAGE_COUNT (1..100)' >&2
  exit 64
fi
exec /run/current-system/sw/bin/ssh -F /dev/null -n -T \
  -i /var/lib/hermes/.hermes/keys/t3-alpha_p384 \
  -o IdentitiesOnly=yes -o IdentityAgent=none -o BatchMode=yes -o StrictHostKeyChecking=yes \
  -o UserKnownHostsFile=/var/lib/hermes/.hermes/keys/t3-alpha_p384_known_hosts \
  -o GlobalKnownHostsFile=/var/lib/hermes/.hermes/keys/t3-alpha_p384_known_hosts \
  -o UpdateHostKeys=no -o PubkeyAcceptedAlgorithms=ecdsa-sha2-nistp384 \
  -o ConnectTimeout=8 -o ServerAliveInterval=10 -o ServerAliveCountMax=2 \
  root@@ALPHA@ "$request"
