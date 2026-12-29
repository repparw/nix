---
type: Runbook
title: Recover S23 native exports through Alpha
description: Validate two app exports and recover them without the handset or its explorer profile.
when: During the Round Sync pilot or recovery of an approved export.
resource: modules/aspects/s23-import.nix
tags: [runbook, recovery, backups, alpha]
---

# Recover S23 native exports through Alpha

Keep the existing Round Sync profile private. Its settings archive contains
`rclone.conf` and can expose every remote. Folder selection does not limit access.

## Enroll only the two approved exporters

Use an idle, unlocked Phone Guard session. Stop on takeover, unexpected
access, unrelated files or possible credential exposure. Record prior settings
without secrets. Leave existing backups untouched.

Round Sync copies everything in `Documents/S23-Exports` before the
[Alpha check](../../modules/scripts/backup/s23-import.sh). Create only the
two empty directories below. Exclude credentials, general backups, archives,
attachments, history and media.

- In [Obtainium](https://wiki.obtainium.imranr.dev/ui_overview/), choose
  `obtainium/`, automatic export on change, apps only and a blank custom name
  for dated files. Confirm the installed version strips per-app credentials.
  Stop if a source URL may contain a secret. Older auto exports can disappear
  before an upload.
- In [Tasks.org](https://tasks.org/docs/backups/), choose `tasks/` as the
  automatic backup location. Confirm a new dated automatic JSON appears
  directly inside it. A manual backup uses a different name. If folder
  permission lapses, check for fallback to app-private storage.

First verify a synthetic transfer outside this tree reaches Alpha's user
`gd-crypt:` remote. Keep the system profile separate. Configure **Copy local
to remote** to `gd-crypt:S23-Exports` on unmetered networks daily before
[Alpha import](../../modules/aspects/s23-import.nix). Never sync or move.
After deployment the importer requires both exports, valid capture dates,
fresh Tasks data and apps-only Obtainium data.

## Prove capture and recovery

Record normal unattended operation, first run after an approved restart,
and retry after missed connectivity. Verify metered skips without disrupting
network access. Check folder grants after reboot. Do not assume charging constraints.

Privately record capture time, relative path and SHA-256 outside the tree.
Compare an automatic Tasks export and a known Obtainium change against both
the decrypted remote and Alpha. Never log contents. Alpha can miss revisions
while asleep.

[Restore Alpha](host-recovery.md#recover-alpha-home-files) after import from each provider
without the phone or explorer profile. Set `receipt` to the absolute path of both
expected digests relative to the import root. From the restored user home run

```sh
(cd Documents/PhoneBackup && sha256sum --check --quiet "$receipt")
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
