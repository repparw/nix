---
type: Runbook
title: Restore host state from offsite backups
description: Inspect and restore host state with native Restic, independently of persistence.
when: Read before testing an offsite host restore or changing boot storage.
resource: modules/aspects/backup.nix
tags: [runbook, recovery, backups, alpha, pi, epsilon, impermanence]
---

# Restore host state from offsite backups

Use a private root shell with Restic, rclone and jq. Repeat [the restore](#restore-into-an-isolated-directory)
with each provider alone. Use the private files below on a surviving backup host (Epsilon for Claro).

| Repository for host `$host`    | `RESTIC_PASSWORD_FILE`              | `RCLONE_CONFIG`                     |
| ------------------------------ | ----------------------------------- | ----------------------------------- |
| `rclone:gd-crypt:restic/$host` | `/run/secrets/resticPassword`       | `/run/secrets/rendered/rclone.conf` |
| `rclone:claro:restic-v2/$host` | `/run/secrets/claroReplicaPassword` | `/run/secrets/replicaRcloneConfig`  |

## Recovery after losing the whole fleet

Keep Git, Bitwarden and provider access independent of the fleet. Save the
**SOPS — repparw_alpha — PQ** Bitwarden note as `$identity` on private tmpfs
(file 0600, directory 0700). Verify `age-keygen -y "$identity"` against
[repparw_alpha](../../.sops.yaml). Older revisions may need the previous key.

From the checkout in Bash with tracing off, set `provider` to `drive`, `claro`
or `legacy`. Exit after recovery and remove the identity separately.

```sh
set -euo pipefail
umask 077
rescue=$(mktemp -d /run/restic-rescue.XXXXXX)
readonly rescue
trap 'rm -rf -- "$rescue"' EXIT
decrypt() { env -i PATH="$PATH" HOME="$rescue" SOPS_AGE_KEY_FILE="$identity" sops decrypt "$@"; }
export RESTIC_PASSWORD_FILE="$rescue/password" RCLONE_CONFIG="$rescue/rclone.conf"
case "$provider" in
  claro)
    file=secrets/epsilon/replica.sops.yaml
    decrypt --extract '["claroReplicaPassword"]' "$file" > "$RESTIC_PASSWORD_FILE"
    decrypt --extract '["replicaRcloneConfig"]' "$file" > "$RCLONE_CONFIG" ;;
  drive|legacy)
    decrypt --extract '["resticPassword"]' secrets/backup.sops.yaml > "$RESTIC_PASSWORD_FILE"
    decrypt --output-type json secrets/rclone.sops.yaml | jq -er --arg p "$provider" '
      if $p == "legacy" then
        "[claro]
type = webdav
vendor = nextcloud
url = \(.rcloneClarodriveUrl)
user = \(.rcloneClarodriveUser)
pass = \(.rcloneClarodrive)"
      else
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
      end' > "$RCLONE_CONFIG" ;;
  *) exit 2 ;;
esac
```

## Restore into an isolated directory

Export `RESTIC_REPOSITORY` from the table. Keep the rescue shell’s exported credentials
or export the two paths from the same row on a surviving host.
Legacy Claro uses `rclone:claro:restic/$host` and job `claro`. Both current
targets use job `offsite`. Select the full `fleet-complete` ID on that target
after tagging. Untagged history needs separate verification. Check space and the listing before
restoring. Require a complete archived `/var/lib/backup-exports/<job>.json`. The
report alone cannot rule out a partial upload.

```sh
set -euo pipefail
umask 077
restic snapshots --json | jq -r '.[] | [.time, .id, (.tags // [] | join(","))] | @tsv'
read -r -p 'Snapshot ID: ' SNAPSHOT_ID
restic ls "$SNAPSHOT_ID"
# For legacy Claro use claro.json instead.
restic dump "$SNAPSHOT_ID" /var/lib/backup-exports/offsite.json | jq -e '.status == "complete"'
RESTORE_DIR=$(mktemp -d /var/tmp/host-restore.XXXXXX)
restic restore --verify "$SNAPSHOT_ID" --target "$RESTORE_DIR"
```

Stop on failure. Verify numeric owners, accounts, SSH keys and [service exports](restore-service-backups.md).
Before [boot](host-persistence.md), install this host's `etc/sops/age/keys.txt`
in persistent `/etc` as root (0600). Match its recipient and test this key alone
on `secrets/<host>/users.sops.yaml` and shared backups, sending output to `/dev/null`.
Extract application archives separately with numeric owners, ACLs and xattrs.
For old checkpoints verify each available manifest.

```sh
(cd "$RESTORE_DIR" && sha256sum --check --quiet var/lib/host-recovery/identity.sha256)
(cd "$RESTORE_DIR/var/lib/host-recovery" && sha256sum --check --quiet application-state.sha256)
```

## Recover Alpha home files

Under `persist/.restic-home-snapshots/<job>/` recover `repparw/` and `containers/config/`.
In writable scratch space keep frozen SQLite files with their matching WAL or journal.
Let SQLite rebuild `-shm`. Never add journals to standalone exports under
`run/home-state-backup/offsite/` (older archives) or `run/restic-backups-offsite/home/`
(live homes). Require `ok` from `sqlite3 "$DB" 'PRAGMA integrity_check;'`.
Restore T3's `.t3/userdata/statev2.sqlite` privately as the user with matching attachments.

## Restore the OpenTofu state

Under [Alpha's archived home](#recover-alpha-home-files), check the affected
root in `Projects/nix/infra/` with `tofu state list -state=...` before replacing
anything. [Cloudflare](../../infra/cloudflare/README.md#encrypted-state-recovery)
also needs its passphrase. Prefer a verified snapshot. Reimporting can adopt
out-of-band drift as the new baseline.

After an authorized apply, import or repair, separately run
`sudo systemctl start --wait restic-backups-offsite.service` on Alpha
and confirm the new snapshot contains the state file.
