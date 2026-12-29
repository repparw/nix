---
type: Runbook
title: Restore host state from offsite backups
description: Inspect and restore host state with native Restic, independently of persistence.
when: Read before testing an offsite host restore or changing boot storage.
resource: modules/aspects/backup.nix
tags: [runbook, recovery, backups, alpha, pi, epsilon, impermanence]
---

# Restore host state from offsite backups

Use a trusted root shell with Restic and rclone. Keep credentials, listings and
restored files private. Choose **one** credential source, then [inspect the
archive](#restore-into-an-isolated-directory). Never rehearse over live data.

For Drive on a surviving backup host, use the credentials rendered by [SOPS](../../modules/aspects/backup.nix).

```sh
export RESTIC_PASSWORD_FILE=/run/secrets/resticPassword
export RCLONE_CONFIG=/run/secrets/rendered/rclone.conf
```

For a new Claro replica on Epsilon, set `RESTIC_PASSWORD_FILE` to
`/run/secrets/claroReplicaPassword` and `RCLONE_CONFIG` to
`/run/secrets/replicaRcloneConfig`. The legacy Claro repository still needs
the original credentials from the rescue procedure.

## Recovery after losing the whole fleet

Keep access to Git, Bitwarden and Google independent of the fleet. The host
key inside Restic cannot unlock its own backup. On a trusted rescue machine,
save the **SOPS — repparw_alpha — PQ** Bitwarden note as a private age identity
(mode `0600` in a `0700` directory on temporary encrypted storage or tmpfs).
Set `identity` to its absolute path. Compare `age-keygen -y "$identity"` with
`repparw_alpha` in [the recipient policy](../../.sops.yaml). SSH keys cannot
replace it. Historical revisions may require the previous identity.

From the repository root, use Bash with tracing off and `age`, `sops` and
`jq` installed. Keep `identity` set in this shell. Reconstruct the Restic
password and both remote configurations under `/run` on tmpfs. Stop on any error.

```sh
set -euo pipefail
umask 077
rescue=$(mktemp -d /run/restic-rescue.XXXXXX)
readonly rescue
trap 'rm -rf -- "$rescue"' EXIT
decrypt() { env -i PATH="$PATH" HOME="$rescue" SOPS_AGE_KEY_FILE="$identity" sops decrypt "$@"; }
export RESTIC_PASSWORD_FILE="$rescue/password" RCLONE_CONFIG="$rescue/rclone.conf"
decrypt --extract '["resticPassword"]' secrets/backup.sops.yaml > "$RESTIC_PASSWORD_FILE"
decrypt --output-type json secrets/rclone.sops.yaml | jq -er '
  "[gdrive]
type = drive
scope = drive
client_id = \(.rcloneDriveId)
client_secret = \(.rcloneDriveSecret)
token = \(.rcloneDriveToken)
[gd-crypt]
type = crypt
remote = gdrive:nixos-backups
password = \(.rcloneCrypt)
[claro]
type = webdav
vendor = nextcloud
url = \(.rcloneClarodriveUrl)
user = \(.rcloneClarodriveUser)
pass = \(.rcloneClarodrive)"' > "$RCLONE_CONFIG"
```

For a Claro replica, use the same rescue shell setup through the two
`export` variables, then substitute these commands for the two decryptions
above. Only the Claro WebDAV section needs to work.

```sh
decrypt --extract '["claroReplicaPassword"]' secrets/epsilon/replica.sops.yaml > "$RESTIC_PASSWORD_FILE"
decrypt --extract '["replicaRcloneConfig"]' secrets/epsilon/replica.sops.yaml > "$RCLONE_CONFIG"
```

Stay in this shell through the restore. Exit to discard the temporary files
and remove the rescue copy of the identity separately.

## Restore into an isolated directory

Replace `pi` with the affected host. For Claro set the repository below to
`rclone:claro:restic-v2/pi` or, for legacy direct captures, `rclone:claro:restic/pi`.
Prefer `fleet-complete` snapshots. Select the ID from the repository after
tagging, which changes the ID. Treat older untagged snapshots as unverified.
An incomplete upload can contain a complete export report.

```sh
export RESTIC_REPOSITORY=rclone:gd-crypt:restic/pi
restic snapshots
read -r -p 'Snapshot ID: ' SNAPSHOT_ID
restic ls "$SNAPSHOT_ID"
```

Check the listing for the files you need and confirm the destination has
enough space before restoring. Verify the archived report for the chosen
job under `/var/lib/backup-exports` (`offsite.json` on both targets,
`claro.json` only for legacy direct captures). Use a different empty restore directory for each provider.

```sh
umask 077
RESTORE_DIR=$(mktemp -d /var/tmp/host-restore.XXXXXX)
restic restore --verify "$SNAPSHOT_ID" --target "$RESTORE_DIR"
```

For a live-home T3 export, recover `/run/restic-backups-offsite/home/.t3/userdata/statev2.sqlite`
as the user's database with private permissions. Check it in isolation without
old journals. For a frozen home keep the database and journals from that
snapshot together. Restore matching attachments before opening T3.

Require a successful exit. Check numeric ownership, accounts, SSH keys and
[service exports](restore-service-backups.md). Before [booting a replacement](host-persistence.md),
restore the correct host's `etc/sops/age/keys.txt` into its persistent `/etc`
as root, mode `0600`. Match the host recipient and test that identity alone
against its `secrets/<host>/users.sops.yaml` and the shared backup files,
redirecting decrypted output to `/dev/null`.

For old checkpoints, run only the checks whose manifests exist.
Extract application archives separately with numeric owners, ACLs and xattrs.

```sh
(cd "$RESTORE_DIR" && sha256sum --check --quiet var/lib/host-recovery/identity.sha256)
(cd "$RESTORE_DIR/var/lib/host-recovery" && sha256sum --check --quiet application-state.sha256)
```

## Recover Alpha home files

Use `offsite` for both providers and `claro` only for legacy direct captures.
Look under `persist/.restic-home-snapshots/<job>/repparw/` and the sibling
`containers/config/`. For raw SQLite files, copy the database and its captured
`-wal` or `-journal` together to writable scratch space. Let SQLite rebuild
`-shm`. Expect `ok` from `sqlite3 "$DB" 'PRAGMA integrity_check;'`.
Older archives pair `home/repparw/` with standalone SQLite exports under
`run/home-state-backup/offsite/`. Never mix journals with those exports.

## Restore the OpenTofu state

Under [Alpha's archived home](#recover-alpha-home-files), check the affected
root in `Projects/nix/infra/` with `tofu state list -state=...` before replacing
anything. [Cloudflare](../../infra/cloudflare/README.md#encrypted-state-recovery)
also needs its passphrase. Prefer a verified snapshot. Reimporting can adopt
out-of-band drift as the new baseline.

After an authorized apply, import or repair, separately run
`sudo systemctl start --wait restic-backups-offsite.service` on Alpha
and confirm the new snapshot contains the state file.
