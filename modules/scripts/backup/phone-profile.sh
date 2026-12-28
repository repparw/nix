#!/usr/bin/env bash
# Generate new, independent upload and recovery credentials on a trusted machine.
set -euo pipefail
set -C
umask 077
[[ ! -e recovery.conf ]]
if [[ $# != 3 || ! $1 =~ ^[a-zA-Z0-9.-]+$ || ! $3 =~ ^/[a-zA-Z0-9_./-]+$ ]]; then
  echo "usage: $0 HOST VERIFIED_ECDSA_HOST_KEY.pub ABSOLUTE_CLIENT_DIRECTORY" >&2
  exit 2
fi
read -r kind key _ < "$2"
[[ $kind == ecdsa-sha2-nistp384 ]]
ssh-keygen -lf "$2" >/dev/null
mkdir phone-profile
cd phone-profile
ssh-keygen -q -t ed25519 -N '' -C phone-backup -f upload
printf '%s %s %s\n' "$1" "$kind" "$key" > known_hosts
password=$(head -c 32 /dev/urandom | base64 | rclone --config /dev/null obscure -)
salt=$(head -c 32 /dev/urandom | base64 | rclone --config /dev/null obscure -)
cat > rclone.conf <<CONFIG
[pi]
type = sftp
host = $1
user = phone-backup
key_file = $3/upload
known_hosts_file = $3/known_hosts
host_key_algorithms = ecdsa-sha2-nistp384
shell_type = none
disable_hashcheck = true

[s23]
type = crypt
remote = pi:/incoming
filename_encryption = standard
directory_name_encryption = true
password = $password
password2 = $salt
CONFIG
sed -n '/^\[s23\]/,$p' rclone.conf | sed 's|^remote = .*|remote = ./incoming|' > ../recovery.conf
