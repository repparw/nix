---
type: Runbook
title: Recover S23 native exports through Alpha
description: Validate two app exports and recover them without the handset or its explorer profile.
when: During the Round Sync pilot or recovery of an approved export.
resource: modules/aspects/s23-import.nix
tags: [runbook, recovery, backups, alpha]
---

# Recover S23 native exports through Alpha

Use the existing Round Sync profile. Never export or import its settings
archive. It contains `rclone.conf` and may expose all explorer credentials.
The destination folder does not limit account permissions.

## Enroll only the two approved exporters

Work during an idle, unlocked Phone Guard session. Stop on takeover,
unexpected access, existing unrelated files or possible credential exposure.
Record prior exporter settings without recording secrets. Do not move or
delete existing backups.

Create a new `Documents/S23-Exports` root with two empty child directories.
Round Sync copies **everything** under this root. Keep all general exports,
config files, archives, attachments, usage history and media outside it.
The [Alpha check](../../modules/scripts/backup/s23-import.sh) runs after upload.

- In [Obtainium](https://wiki.obtainium.imranr.dev/ui_overview/), choose
  `obtainium/`, automatic export on change, apps only and a blank custom name
  for dated files. Confirm the installed version strips per-app credentials.
  Stop if a source URL may contain a secret. Older auto exports can disappear
  before an upload.
- In [Tasks.org](https://tasks.org/docs/backups/), choose `tasks/` as the
  automatic backup location. Confirm a new dated automatic JSON appears
  directly inside it. A manual backup uses a different name. If folder
  permission lapses, check for fallback to app-private storage.

Before enrolling the phone, transfer a synthetic file through a separate
test folder outside `S23-Exports`. Confirm that the phone and Alpha user
profile address the same encrypted `gd-crypt:` remote. Then target
`gd-crypt:S23-Exports`.
Keep the system backup profile separate. Use **Copy local to remote**,
unmetered only, with one daily trigger before the
[Alpha import](../../modules/aspects/s23-import.nix). Never use Sync or Move.
The timer starts with the reviewed Alpha deployment. Until both exporters
have produced files, the import fails closed. It checks capture dates,
rejects stale Tasks backups and requires apps-only Obtainium exports.
A credential embedded in a URL can still leak before the import check.

## Prove capture and recovery

Record three unattended runs. Include a normal run, the first run after an
approved restart, and recovery at the next trigger after a missed connection.
Check that metered transfers are skipped. Use naturally occurring network
changes unless a controlled test is separately approved. Do not rely on
worker success or assume a charging constraint.

For each app privately retain the source capture time, relative path and
SHA-256 digest outside the export tree. Verify a real Tasks automatic backup
and an Obtainium change independently against the decrypted remote and
Alpha's local copy. Never log file contents. Recheck both folder grants
after restart. An unchanged Obtainium export needs a known change to prove
freshness. Alpha may miss intervening revisions while asleep.

Use [host recovery](host-recovery.md) with fleet credentials on a surviving
host. Select a completed Alpha snapshot after import for each repository.
Set `job` to `offsite` for Drive or `claro` for Claro. Set `receipt` to an
absolute path containing both expected digests relative to the import root.
Run separately in fresh private storage without a handset or explorer config.

```sh
set -eu
umask 077
case "$job" in
  offsite) export RESTIC_REPOSITORY=rclone:gd-crypt:restic/alpha ;;
  claro) export RESTIC_REPOSITORY=rclone:claro:restic/alpha ;;
  *) exit 2 ;;
esac
root="/persist/.restic-home-snapshots/$job/repparw/Documents/PhoneBackup"
scratch=$(mktemp -d /var/tmp/s23-restore.XXXXXXXX)
restic restore --verify "$SNAPSHOT_ID" --target "$scratch" --include "$root"
(cd "$scratch$root" && sha256sum --check --quiet "$receipt")
```

Keep restored files isolated. Test application imports only in empty
profiles with sync disabled. This covers exported records only. Attachments,
account credentials and full device recovery remain separate.

## Pause and roll back

Disable the new Round Sync trigger. Stop the new Alpha user timer and
service if deployed. Restore the previous exporter settings without moving
files. Revert the Alpha change via normal deployment. Preserve the remote
files, local captures, fleet history and Pi state. Dated copies accumulate
even when apps prune their own history. Review space before any cleanup.
