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

Run as root with rendered backup credentials. In a rescue shell, use
`nix shell nixpkgs#restic nixpkgs#rclone nixpkgs#sops` for the tools.
Choose the host and a completed snapshot ID before restoring.

```sh
export RESTIC_REPOSITORY="rclone:gd-crypt:restic/${HOST:?set the source host}"
export RESTIC_PASSWORD_FILE=/run/secrets/resticPassword
export RCLONE_CONFIG=/run/secrets/rendered/rclone.conf
restic snapshots
restic ls "${SNAPSHOT_ID:?select a completed snapshot}"
umask 077
RESTORE_DIR=$(mktemp -d /var/tmp/host-restore.XXXXXX)
restic restore --verify "$SNAPSHOT_ID" --target "$RESTORE_DIR"
```

- Never restore directly over live paths during a rehearsal, and recreate swap
  rather than restoring it.
- For SQLite files, copy the database together with its `-wal`/`-journal` files
  and verify with `sqlite3 "$DB" 'PRAGMA integrity_check;'`.

## Recover Alpha home files

Use `restic ls "$SNAPSHOT_ID"` to identify the layout before restoring into
an isolated directory. New archives keep selected home files together under
`persist/.restic-home-snapshots/<job>/repparw/`, where `<job>` is `offsite`
or `claro`. Look for container configuration in the sibling `containers/config/`
directory. Retention groups snapshots by host and tags across path changes.
Before a migration, give one verified recovery point a distinct tag with
`restic tag --add pre-migration "$SNAPSHOT_ID"`. Record its new ID with
`restic snapshots --tag pre-migration`. Remove the tag only after verifying
the replacement restore. Files dropped from scope otherwise expire with
the last snapshot that included them.

Older archives may also contain SQLite exports under
`run/home-state-backup/offsite/`. Restore them alongside the corresponding
files under `home/repparw/`. Expect to sign in again after restoring Helium.

## Restore the OpenTofu state

Locate `Projects/nix/infra/terraform.tfstate` (or `router/terraform.tfstate`)
inside the isolated Alpha restore and inspect it with
`tofu state list -state=...` before replacing the live file. Prefer a verified
snapshot over `tofu import`, which adopts out-of-band drift. Cloudflare uses
[encrypted state](../../infra/cloudflare/README.md#encrypted-state-recovery) and
requires its passphrase.

## Recovery after losing the whole fleet

The personal Age recipient in `.sops.yaml` matches the Age conversion of
alpha's user SSH public key, `~/.ssh/id_ed25519.pub`. Its corresponding private
SSH key can recreate the Age identity. A separate Age key file is unnecessary.
The P-384 login key cannot recreate that identity. The host Ed25519 key in
`/etc/ssh` decrypts secrets on Alpha, but a copy inside Restic cannot unlock
the repository that contains it. Test an independent copy of the personal
Ed25519 key retrieved from the vault.

Locate that identity in a password manager or offline storage. Compare its
derived public recipient with `.sops.yaml`, and test decryption of the backup,
rclone and host bootstrap SOPS files on an independent machine, redirecting
plaintext away from logs. Also retain access to the Git repository and Google
account/recovery factors. Do not paste private keys or passwords into chat.

If the identity cannot be found, create a replacement on the independent
machine, store it there securely, add its public recipient to the appropriate
rules, and rekey while an existing host can still decrypt. Verify the new
identity before removing the old recipient. Merely creating another key on
pi/epsilon/alpha does not establish independent recovery.

## Related

- [Change host persistence](host-persistence.md)
- [Fleet operations](../../.agents/skills/fleet-operations/SKILL.md)
- [Restore service backups](restore-service-backups.md)
