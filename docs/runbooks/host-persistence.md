---
type: Runbook
title: Change host persistence
description: Boot constraints, storage-change prerequisites, and persistence verification.
when: Read before changing host persistence, updating its inventory, or reviewing persistence and recovery checks.
resource: modules/aspects/persistence.nix
tags: [impermanence, persistence, pi, epsilon, recovery, backups]
---

# Change host persistence

## Before changing storage

1. Arrange rescue boot or console access. SSH cannot fix a failed initrd.
   A generation rollback cannot undo repartitioning. Never apply partition
   tables to a running system disk.
2. Rehearse [recovery using independent credentials](host-recovery.md#recovery-after-losing-the-whole-fleet).
   Compare `restic ls "$SNAPSHOT_ID"` with `findmnt` and the state you need.
   Persistence does not imply backup coverage. Check nested filesystems,
   symlink targets, container roots and archives under `/persist` separately.
   Make an independent copy of anything missing before discarding storage.
3. With authorization, protect a verified snapshot before changing coverage.
   [Retention groups by host and tags](../../modules/aspects/backup.nix).
   Run `restic tag --add pre-migration "$SNAPSHOT_ID"` and record the **new**
   ID from `restic snapshots --tag pre-migration`. Keep the tag until you
   verify a restore from the replacement backup.

## Preserve the boot and identity constraints

- Check the actual mounts before rolling back Alpha's root. An existing
  `@home` subvolume alone does not prove that `/home` is mounted there.
  Check `/nix` and live container data as well.
- Keep Alpha's active swapfile on a separate subvolume so root snapshots
  still work. Set NOCOW on the swap directory and file only. The Btrfs
  `nodatacow` mount option would affect the entire filesystem.
- Preserve all of `/boot`. Epsilon's GRUB needs the backing boot path and
  copied kernels.
- Keep `pcie_brcmstb` alongside `nvme` in [Pi's initrd](../../modules/hosts/pi.nix).
  The PCIe controller must enumerate the drive before `/nix` can mount.
  Link training can exceed 90 seconds. Allow for that delay, but stop boot
  if the home volume stays missing so services cannot write to an empty mount point.
- On a [temporary root](../../modules/aspects/persistence.nix), make `/persist`
  available in the initrd and `/var/lib/nixos` available before allocating users.
  Preserve `/etc` as a unit. Individual file binds break
  [atomic password changes](https://github.com/nix-community/impermanence/issues/120).
  Check Epsilon's persisted service drop-ins before removing any helpers under
  `/var/lib/credential-remediation`.

## Verify before boot

Stop writers or use consistent exports. Preserve numeric ownership (including
shifted container IDs), modes, ACLs, xattrs and symlinks. Recreate swap.
Check the machine ID, SSH host keys, account files and password equality
without printing hashes. Verify the [host age identity](host-recovery.md#restore-into-an-isolated-directory)
at `/persist/etc/sops/age/keys.txt` before writing the hostname to
`/persist/.host-persistence-ready`. The marker cannot detect missing application data.

For configuration changes, run the persistence checks before activation.

```sh
nix build --no-link --no-update-lock-file '.#checks.x86_64-linux.host-persistence'
nix build --no-link --no-update-lock-file '.#checks.x86_64-linux.host-persistence-vm'
```

Change the root layout outside automatic deployment. Verify boot, attached
storage, login and service data on one host before proceeding to another.
