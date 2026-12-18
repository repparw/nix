---
type: Runbook
title: Disaster recovery from offsite backups
description: Rescue-shell restore procedure when the normal host or fleet is unavailable.
when: Read when restoring host state from offsite Restic backups in a rescue environment.
resource: modules/aspects/backup.nix
tags: [runbook, recovery, backups, alpha, pi, epsilon, impermanence]
---

# Disaster recovery from offsite backups

Use native Restic to inspect and restore snapshots into an isolated directory.
Live backup scope, retention, and export wiring live in
[backup.nix](../../modules/aspects/backup.nix) and `modules/hosts/*.nix`.

## Restore into an isolated directory

Run as root with rendered backup credentials (or bootstrap them from `.sops.yaml`
using the `personal_ed25519` key stored in the password vault when the whole
fleet is lost; `nix shell nixpkgs#restic nixpkgs#rclone nixpkgs#sops` provides
the tools in a rescue shell):

```sh
export RESTIC_REPOSITORY=rclone:gd-crypt:restic/<host>
export RESTIC_PASSWORD_FILE=/run/secrets/resticPassword
export RCLONE_CONFIG=/run/secrets/rendered/rclone.conf
restic snapshots
restic ls "$SNAPSHOT_ID"
umask 077
RESTORE_DIR=$(mktemp -d /var/tmp/host-restore.XXXXXX)
restic restore --verify "$SNAPSHOT_ID" --target "$RESTORE_DIR"
```

- Never restore directly over live paths during a rehearsal, and recreate swap
  rather than restoring it.
- For SQLite files, copy the database together with its `-wal`/`-journal` files
  and verify with `sqlite3 "$DB" 'PRAGMA integrity_check;'`.
- Before dropping backup paths, tag a known-good snapshot with
  `restic tag --add pre-migration "$SNAPSHOT_ID"` so `--group-by host,tags`
  keeps it until the replacement restore is verified.

## Restore the OpenTofu state

Locate `Projects/nix/infra/terraform.tfstate` (or `router/terraform.tfstate`)
inside the isolated Alpha restore and inspect it with
`tofu state list -state=...` before replacing the live file. Prefer a verified
snapshot over `tofu import`, which adopts out-of-band drift. Cloudflare uses
[encrypted state](../../infra/cloudflare/README.md#encrypted-state-recovery) and
requires its passphrase.

## Related

- [Change host persistence](host-persistence.md)
- [Fleet operations](../../.agents/skills/fleet-operations/SKILL.md)
- [Restore service backups](restore-service-backups.md)
