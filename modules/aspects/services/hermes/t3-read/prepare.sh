#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 2 || $1 != *.pub || ! -f $1 || -e $2 ]]; then
  echo 'Usage: prepare.sh HERMES_P384.pub NEW_OUTPUT_DIRECTORY' >&2
  exit 64
fi
here=$(cd "$(dirname "$0")" && pwd)
aspects=$here/../../..
alpha=$(nix eval --raw --file "$aspects/../entities.nix" --apply 'f: (f {}).den.hosts.x86_64-linux.alpha.lanAddress')
mapfile -t lines < "$1"
[[ ${#lines[@]} == 1 ]]
read -r type key _ <<< "${lines[0]}"
[[ $type == ecdsa-sha2-nistp384 && $key =~ ^[A-Za-z0-9+/]+={0,2}$ ]]
printf '%s %s\n' "$type" "$key" | ssh-keygen -lf - >/dev/null
if grep -Fq -- "$key" "$aspects/cli/ssh.nix" "$aspects"/ssh-hosts/*.pub; then
  echo 'Hermes requires a dedicated identity.' >&2
  exit 1
fi

mkdir -m 0700 "$2"
printf 'restrict,command="/run/current-system/sw/bin/runuser -u repparw -- /home/repparw/.local/libexec/hermes-t3-read" %s %s hermes-t3-alpha-read-p384\n' "$type" "$key" > "$2/authorized_key"
awk -v host="$alpha" '{print host, $1, $2}' "$aspects"/ssh-hosts/alpha-{p384,hybrid}.pub > "$2/t3-alpha_p384_known_hosts"
sed "s/@ALPHA@/$alpha/" "$here/read-p384.sh" > "$2/read-p384.sh"
chmod 0755 "$2/read-p384.sh"
install -m 0755 "$here/hermes-t3-read" "$2/hermes-t3-read"
