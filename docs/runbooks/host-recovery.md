---
type: Runbook
title: Restore host state from offsite backups
description: Inspect and restore host state with native Restic, independently of persistence.
when: Read before testing an offsite host restore or changing boot storage.
resource: modules/aspects/backup.nix
tags: [runbook, recovery, backups, alpha, pi, epsilon, impermanence]
---

# Restore host state from offsite backups

Use native Restic to inspect and restore the daily offsite snapshots. The
manual `host-recovery` command is retired. Existing snapshots and local
`/var/lib/host-recovery` artifacts remain intact and stay covered by the daily
backups.

## Inspect scope and consistency

Before a storage change, inspect the evaluated job and the live mount layout:

```sh
nix eval --json --no-update-lock-file '.#nixosConfigurations.pi.config.services.restic.backups.offsite.paths'
nix eval --raw --no-update-lock-file '.#nixosConfigurations.pi.config.services.restic.backups.offsite.dynamicFilesFrom'
nix eval --json --no-update-lock-file '.#nixosConfigurations.pi.config.services.restic.backups.offsite.exclude'
findmnt
```

All three hosts use [backup](../../modules/aspects/backup.nix).
Pi and Epsilon select files from the live home and stage `~/services`
separately. Restore that tree from the [service export](restore-service-backups.md).
Alpha selects files from a
read-only snapshot of `/home`. Check `dynamicFilesFrom` as well as `paths`
and inspect the archive with `restic ls` before relying on it.

Daily jobs use `--one-file-system`. Restic compares device IDs: it traverses
same-device bind mounts but skips nested filesystems on other devices unless
they are explicit backup roots. Each configured path is its own root, so the
bind-mounted `/etc`, homes, and container state are included. Nested firmware
and EFI partitions are included explicitly alongside `/boot`. Compare the
configured paths with `findmnt` whenever the layout changes.

Persistence and offsite coverage are separate policies. `/persist` itself is
not a backup root: undeclared archives beneath it, `/nix/store`, and persistent
paths outside the configured job remain outside daily scope. Restic does not
follow symlinks to add their targets. Daily jobs exclude reproducible caches,
container runtime mounts, and swap. Do not interpret a successful daily job as
a full-disk image or an atomic application snapshot.

Use native application backups or exports for consistent database restoration.
The [scheduled offsite operation](fleet-operations.md) refreshes its registered
native producers before upload. Start `restic-backups-offsite.service` to run
that same path manually.
Live filesystem copies do not stop databases. Old
`application-state.tar` checkpoints, when present, describe their capture time.
This change does not refresh them. See [Restore service backups](restore-service-backups.md).
Before repartitioning or discarding state beyond daily scope, make and verify
an independent checkpoint of that state and preserve the boot layout.

## Restore the OpenTofu state

Alpha archives OpenTofu state inside a read-only Btrfs snapshot of `/home`.
The state records resource identities and the last applied state. Treat it as
sensitive and keep it out of Git.

After an apply, import, or state repair, run
`sudo systemctl start --wait restic-backups-offsite.service` separately from
OpenTofu. The job rejects locked, malformed or previously seen but missing
OCI and router state. Cloudflare uses [encrypted state](../../infra/cloudflare/README.md#encrypted-state-recovery)
and requires its passphrase for validation.

To recover, locate the [archived home](#recover-alpha-home-files) in an
isolated restore. Inspect `Projects/nix/infra/terraform.tfstate` with
`tofu state list -state=...` before replacing the live file. Prefer a verified
snapshot over an import, which can adopt out-of-band drift as the new baseline.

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

For SQLite recovery, copy the database and any captured `-wal` or `-journal`
files together into a writable isolation directory. SQLite rebuilds the
`-shm` file as needed. For older archives, restore ordinary files from
`home/repparw/` and merge any corresponding SQLite exports from
`run/home-state-backup/offsite/` before restoring the application. Run
`sqlite3 "$DB" 'PRAGMA integrity_check;'` on the isolated copy and expect `ok`.

A power loss can leave a snapshot under `/persist/.restic-home-snapshots`. The
next run of the corresponding job deletes its stale read-only snapshot before
taking a fresh one. To reclaim space manually, stop both
`restic-backups-<job>.timer` and `restic-backups-<job>.service`. Verify the
path with `sudo btrfs subvolume show /persist/.restic-home-snapshots/<job>`.
Delete that subvolume with
`sudo btrfs subvolume delete /persist/.restic-home-snapshots/<job>`, then
start the timer again.

After verifying a successful replacement offsite backup, remove any legacy
export data under `/var/lib/home-state-backup/offsite/`. Keep the sibling
`.critical-seen` directory, which records previously seen OpenTofu state files.

## Restore into an isolated directory

Run as root on a host with the existing rendered backup credentials. Set
`SNAPSHOT_ID` to a completed snapshot's hexadecimal ID from `restic snapshots`.
For example, inspect pi's repository from epsilon:

```sh
export RESTIC_REPOSITORY=rclone:gd-crypt:restic/pi
export RESTIC_PASSWORD_FILE=/run/secrets/resticPassword
export RCLONE_CONFIG=/run/secrets/rendered/rclone.conf
restic snapshots
restic ls "$SNAPSHOT_ID"
umask 077
RESTORE_DIR=$(mktemp -d /var/tmp/host-restore.XXXXXX)
restic restore --verify "$SNAPSHOT_ID" --target "$RESTORE_DIR"
```

Confirm the rendered credential paths against the host's evaluated job before
use. If Restic or rclone is absent from the rescue environment, provide both
with `nix shell nixpkgs#restic nixpkgs#rclone`. Never print the password or
rendered rclone configuration. Logs and restored trees contain private data.
Require a successful restore exit and keep the isolated tree for inspection.

Check restored account files, SSH identity, application exports, and numeric
ownership before considering a real restore. When restoring old checkpoints,
verify the identity manifest from the restored root and the application manifest
from its artifact directory, without printing the recorded hashes:

```sh
(cd "$RESTORE_DIR"; sha256sum --check --quiet var/lib/host-recovery/identity.sha256)
(cd "$RESTORE_DIR/var/lib/host-recovery"; sha256sum --check --quiet application-state.sha256)
```

Run each check only when its manifest exists. Extract a stopped-application archive into
a separate directory with numeric ownership, ACLs, and xattrs preserved.
Check SQLite integrity and use the application's native restore validation.
These checks do not prove external-device connectivity or interactive login.

Before a real restore, use rescue access, reconcile disks and firmware, restore
state with its numeric ownership and attributes, and verify the boot path.
A successful offsite rehearsal does not make a failed initrd recoverable over
SSH. Never restore over live paths during a rehearsal or apply partition tables
to a running host. Recreate swap rather than restoring its contents.

## Recovery after losing the whole fleet

Retrieve the **SOPS — repparw_alpha — PQ** Secure Note from Bitwarden on
an independent trusted machine. Save the note body as a private age identity
file (mode `0600` inside a `0700` directory). The SSH key cannot recreate
this identity. Keep the previous identity for historical revisions.

Use `age-keygen -y` on that file and compare its public recipient with
`repparw_alpha` in [the recipient policy](../../.sops.yaml). From the repository
root, set `identity` to the absolute path of the restored file and verify
recovery without falling back to local SSH or age identities.

```sh
(
  set -eu
  empty=$(mktemp -d)
  trap 'rmdir "$empty"' EXIT
  for file in secrets/backup.sops.yaml secrets/rclone.sops.yaml secrets/*/users.sops.yaml; do
    env -i HOME="$empty" SOPS_AGE_KEY_FILE="$identity" "$(command -v sops)" decrypt "$file" >/dev/null
  done
)
```

Keep Git, Bitwarden and Google recovery factors accessible outside the fleet.
The host key inside Restic cannot unlock its own backup. Restore
`etc/sops/age/keys.txt` from the correct host snapshot into the target's
persistent `/etc` tree before boot. Require root ownership and mode `0600`.
Verify the recipient against the matching host anchor and repeat the
decryption test with only that host's user file and the shared files.

If the identity cannot be found, create a replacement on the independent
machine, store it there securely, add its public recipient to the appropriate
rules, and rekey while an existing host can still decrypt. Verify the new
identity before removing the old recipient. Merely creating another key on
pi/epsilon/alpha does not establish independent recovery.

## Related

- [Change host persistence](host-persistence.md)
- [Fleet operations](fleet-operations.md)
- [Restore service backups](restore-service-backups.md)
