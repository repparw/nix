---
type: Runbook
title: Restore host state from offsite backups
description: Inspect and restore host state with native Restic, independently of persistence.
when: Read before testing an offsite host restore or changing boot storage.
resource: modules/aspects/backup.nix
tags: [runbook, recovery, backups, alpha, pi, epsilon, impermanence]
---

# Restore host state from offsite backups

Use a trusted root shell with Restic, rclone and jq. Keep credentials, listings and
restored files private. Choose **one** credential source, then [inspect the
archive](#restore-into-an-isolated-directory). Never rehearse over live data.

On a surviving host, use the [SOPS credentials](../../modules/aspects/backup.nix)
for Drive, direct Claro and archived Claro repositories.

```sh
export RESTIC_PASSWORD_FILE=/run/secrets/resticPassword
export RCLONE_CONFIG=/run/secrets/rendered/rclone.conf
```

For a Claro replica on Epsilon, use the same rclone config and set
`RESTIC_PASSWORD_FILE=/run/secrets/claroReplicaPassword` instead. Other hosts
can access the provider but lack that password. If Epsilon is lost, follow
the offline procedure below with `provider=replica`. The shared provider
credential allows deletion even without the repository password.

## Recovery after losing the whole fleet

Keep access to Git, Bitwarden and both providers independent of the fleet. The host
key inside Restic cannot unlock its own backup. On a trusted rescue machine,
save the **SOPS — repparw_alpha — PQ** Bitwarden note as a private age identity
(mode `0600` in a `0700` directory on temporary encrypted storage or tmpfs).
Set `identity` to its absolute path. Compare `age-keygen -y "$identity"` with
`repparw_alpha` in [the recipient policy](../../.sops.yaml). SSH keys cannot
replace it. Historical revisions may require the previous identity.

From the repository root, use Bash with tracing off and `age`, `sops` and
`jq` installed. Set `provider` to `drive`, `legacy` (direct Claro), `archive`
(direct Claro saved on Drive), or `replica` (Claro v2). Use a clean shell for
each provider. For a replica, use a Git revision containing the encrypted
`claroReplicaPassword`. Stop on any error.

```sh
set -euo pipefail
umask 077
rescue=$(mktemp -d /run/restic-rescue.XXXXXX)
readonly rescue
trap 'rm -rf -- "$rescue"' EXIT
decrypt() { env -i PATH="$PATH" HOME="$rescue" SOPS_AGE_KEY_FILE="$identity" sops decrypt "$@"; }
export RESTIC_PASSWORD_FILE="$rescue/password" RCLONE_CONFIG="$rescue/rclone.conf"
case "$provider" in
  drive|archive|legacy) decrypt --extract '["resticPassword"]' secrets/backup.sops.yaml ;;
  replica) decrypt --extract '["claroReplicaPassword"]' secrets/epsilon/users.sops.yaml ;;
  *) exit 2 ;;
esac > "$RESTIC_PASSWORD_FILE"
decrypt --output-type json secrets/rclone.sops.yaml | jq -er --arg provider "$provider" '
  if $provider == "drive" or $provider == "archive" then
    "[gdrive]
type = drive
scope = drive
client_id = \(.rcloneDriveId)
client_secret = \(.rcloneDriveSecret)
token = \(.rcloneDriveToken)
[gd-crypt]
type = crypt
remote = gdrive:nixos-backups
password = \(.rcloneCrypt)"
  else
    "[claro]
type = webdav
vendor = nextcloud
url = \(.rcloneClarodriveUrl)
user = \(.rcloneClarodriveUser)
pass = \(.rcloneClarodrive)"
  end' > "$RCLONE_CONFIG"
```

Stay in this shell through the restore. Exit to discard the temporary files
and remove the rescue copy of the identity separately.

## Restore into an isolated directory

Set `host` and `provider` before selecting a snapshot. For an archive, list
`rclone lsf gd-crypt:restic-archive/ --dirs-only` and set `archive_date` to the
directory's date suffix. The archive retains the direct job's snapshot IDs
and report names. Verify it separately with `restic check --read-data`.

Before switching a host to verified Drive captures, independently restore a
known good Drive capture and its Claro replica using only the offline identity
above. Match the host, capture time and tree. Tagging and copying can change
snapshot IDs. Check the archived export report and restored SQLite integrity
on both sides.
Never promote an incomplete capture. Keep direct Claro running throughout.

Before retiring a direct job, verify fresh scheduled replication, alert delivery
and independent restores. Preserve the last known-good direct backup and any
unique history. Check untagged snapshots separately. A newer capture alone
cannot prove historical coverage.

```sh
set -euo pipefail
case "$provider" in
  drive) export RESTIC_REPOSITORY="rclone:gd-crypt:restic/${host:?}" ;;
  archive) export RESTIC_REPOSITORY="rclone:gd-crypt:restic-archive/${host:?}-${archive_date:?}" ;;
  legacy) export RESTIC_REPOSITORY="rclone:claro:restic/${host:?}" ;;
  replica) export RESTIC_REPOSITORY="rclone:claro:restic-v2/${host:?}" ;;
  *) exit 2 ;;
esac
restic snapshots
read -r -p 'Snapshot ID: ' SNAPSHOT_ID
restic ls "$SNAPSHOT_ID"
```

Older direct Claro snapshots may have only `offsite.json` or no report.
Use the listing to identify those archives and inspect them separately
for recovery. Never count them as proof of a successful cutover.

For current captures, require a complete report before proceeding.

```sh
report=offsite.json
if [[ $provider == legacy || $provider == archive ]]; then report=claro.json; fi
restic dump "$SNAPSHOT_ID" "/var/lib/backup-exports/$report" | jq -es 'length == 1 and .[0].status == "complete"'
```

Check the listing for the files you need and confirm the destination has
enough space before restoring.

```sh
umask 077
RESTORE_DIR=$(mktemp -d /var/tmp/host-restore.XXXXXX)
restic restore --verify "$SNAPSHOT_ID" --target "$RESTORE_DIR"
```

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

## Recover T3 from a live home backup

For verified Drive captures and their replicas, restore
`run/restic-backups-offsite/home/.t3/userdata/statev2.sqlite` with the
attachments from the same snapshot. Older standalone exports are under
`run/home-state-backup/offsite/`. Never add a WAL or journal to a standalone
export. Check the database privately as the user before launching T3.

## Recover Alpha home files

Look under `persist/.restic-home-snapshots/<job>/repparw/` and the sibling
`containers/config/`. For raw SQLite files, copy the database and its captured
`-wal` or `-journal` together to writable scratch space. Let SQLite rebuild
`-shm`. Expect `ok` from `sqlite3 "$DB" 'PRAGMA integrity_check;'`.

## Restore the OpenTofu state

Under [Alpha's archived home](#recover-alpha-home-files), check the affected
root in `Projects/nix/infra/` with `tofu state list -state=...` before replacing
anything. [Cloudflare](../../infra/cloudflare/README.md#encrypted-state-recovery)
also needs its passphrase. Prefer a verified snapshot. Reimporting can adopt
out-of-band drift as the new baseline.

After an authorized apply, import or repair, separately run
`sudo systemctl start --wait restic-backups-offsite.service` on Alpha
and confirm the new snapshot contains the state file.
