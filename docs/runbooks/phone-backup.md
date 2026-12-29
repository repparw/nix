---
type: Runbook
title: Rehearse and recover an encrypted S23 export
description: Test the Pi inbox, enroll a restricted sender after approval and recover without the phone.
when: Before enabling the pilot or recovering an S23 export.
resource: modules/aspects/phone-backup.nix
tags: [runbook, recovery, backups, pi]
---

# Rehearse and recover an encrypted S23 export

The [Pi aspect](../../modules/aspects/phone-backup.nix) defaults to disabled.
Pi opts in with a dedicated public key. Start with a synthetic canary.
The first real export is a list of installed package IDs, without app data.
Use a separate empty directory and add only individually approved native
exports after testing their import. Never copy a parent backup directory,
signing keys, usage history, photos or media. This cannot read private
Android storage or establish AWS, Google or Samsung restore coverage.

## Rehearse locally

Run from the repository on x86-64 Linux with KVM. The first build may
download the NixOS test closure. The VM creates its own SSH identities,
representative NVMe mount, encrypted files and two local Restic repositories.

```sh
nix build --no-update-lock-file --no-link -L .#legacyPackages.x86_64-linux.phone-backup-vm
```

The [drill](../../modules/_tests/phone-backup.sh) removes the client profile
and unmounts the inbox before recovering both same-day revisions. Automatic
retention protects the two latest verified snapshots. The drill makes no provider or Android calls.

## Enable only after approval

1. Check `findmnt --mountpoint /home/repparw` and `df -h /home/repparw` on Pi.
   Require the dedicated NVMe ext4 mount and room for a 1 GiB allocation plus
   fleet headroom. Check **both** provider quotas separately before activation.
   The local cap includes filesystem overhead, old files and temporary copies.
   It cannot bound retained history or transfer charges. Start with a tiny fixture.
2. On a trusted workstation create a fresh private directory outside the checkout
   and cloud sync. Authenticate Pi with the fleet's pinned SSH identity. The
   [fleet pin](../../modules/aspects/cli/ssh-host-keys/pi.pub) is a hybrid key.
   Fetch the separate P-384 public key over that verified connection for rclone.
   Set `repo` to the checkout and `client_dir` to the final absolute, app-private
   directory accessible to the client. For the workstation rehearsal use
   `client_dir="$PWD/phone-profile"`.

   ```sh
   set -eu
   umask 077
   { printf 'pi '; cat "$repo/modules/aspects/cli/ssh-host-keys/pi.pub"; } > fleet-pin
   ssh -o ControlPath=none -o HostKeyAlias=pi -o GlobalKnownHostsFile=/dev/null \
     -o UserKnownHostsFile="$PWD/fleet-pin" -o HostKeyAlgorithms=ssh-mldsa44-ed25519 \
     -o BatchMode=yes -o StrictHostKeyChecking=yes -o UpdateHostKeys=no \
     -o ClearAllForwardings=yes pi 'cat /etc/ssh/ssh_host_ecdsa_p384_key.pub' > pi.pub
   bash "$repo/modules/scripts/backup/phone-profile.sh" pi pi.pub "$client_dir"
   ```

3. Escrow `recovery.conf` in independent encrypted storage accessible without
   the S23 or Pi. It contains the crypt password and salt in reversible form.
   Keep the upload private key, rclone config and recovery file out of Git,
   the Nix store, logs and shared storage. Only `phone-profile/upload.pub`
   goes to Pi. Use a fresh key and crypt profile for each enrollment. Keep old
   recovery profiles while their snapshots exist.

   For this enrollment, recover the dated `recovery.conf.age` from Alpha's
   `Documents/PhoneBackup-Recovery` or its [host backup](host-recovery.md).
   Use the rescue identity from that procedure on private temporary storage.
   The separate sender archive is unnecessary for recovery.

   ```sh
   umask 077
   age -d -i "$identity" -o "$PWD/recovery.conf" "$recovery_envelope"
   export RECOVERY_CONFIG="$PWD/recovery.conf"
   ```

4. After approval, set `modules.phoneBackup.publicKeyFile` in Pi's NixOS config
   to a Nix path containing **only** that dedicated public key. Review and deploy
   through the fleet procedure. Require a successful build of the promoted
   Pi revision before switching. No extra SSH port is needed. Verify the
   pinned tailnet address from the intended client. Expect no mount until
   provisioning. In a root shell on Pi run the following once.

   ```sh
   phone-backup-provision
   systemctl start srv-phone.mount
   systemctl start phone-storage-ready.service
   findmnt --mountpoint /srv/phone
   ```

   Stop on any failure. Never reformat an existing image. The provisioner locks
   its parent against renames. The server accepts SFTP writes only in the inbox.
   A compromised client can still overwrite or delete that copy.

5. Use only the `s23:` crypt remote. Never target the underlying `pi:` remote
   directly. With a dedicated empty source directory, create a tiny synthetic
   JSON file, retain its SHA-256 digest offline and exercise the same copy path
   as the VM.

   ```sh
   mkdir synthetic
   printf '{"demo":"pilot-one"}\n' > synthetic/state.json
   sha256sum synthetic/state.json
   rclone --config phone-profile/rclone.conf copy synthetic s23:
   ```

   Use **copy**, never mirror, sync, move or delete. A deleted source stays
   on Pi. A same-size edit needs a changed modification time outside SFTP's
   timestamp resolution. Use unique filenames if the exporter preserves times.
   After an interruption, retry the same copy. Check space for abandoned
   temporary files before large retries. The jobs exclude visible `*.partial`
   files. A client can also encrypt temporary names. Pause all transfers,
   compare against a verified restore and obtain cleanup approval before
   removing confirmed leftovers. Never remove ciphertext by guesswork.

## Check recovery without the sender

After authorized scheduled backups, inspect each job's result and completed
snapshot independently. Follow [host recovery](host-recovery.md) with the
matching credentials and a separate empty scratch directory per repository.
Use `rclone:gd-crypt:restic/pi` and `rclone:claro:restic-v2/pi` in turn. A
successful local storage check proves neither source freshness nor upload.
A stopped or unhealthy volume leaves the host snapshot incomplete and
prevents promotion and retention for that run. Check `phone-storage-ready.service` and the mount before
the next backup. The check never starts a stopped volume.
Compare a known changed canary against each restore. Unchanged exports alone
cannot distinguish a quiet app from an offline device.

With `RESTIC_REPOSITORY`, `SNAPSHOT_ID`, `RESTORE_DIR` and the absolute path
`RECOVERY_CONFIG` set for the chosen copy, run on private scratch storage.

```sh
restic restore --verify "$SNAPSHOT_ID" --target "$RESTORE_DIR" --include /srv/phone/s23/incoming
cd "$RESTORE_DIR/srv/phone/s23"
rclone --config "$RECOVERY_CONFIG" copy s23: ./recovered
sha256sum recovered/state.json
```

Require a digest match and a successful read of the synthetic JSON. Keep
the recovered files isolated. A complete app recovery also needs an app-specific
import rehearsal. Do not reset the phone.

## Android acceptance and rollback

Before scheduling any device, verify an existing client's key pinning, private
key storage, scoped source access, copy mode, unmetered network behavior,
charging constraint, reboot scheduling and offline retries with synthetic
files. Round Sync's scheduled copy alone does not establish these guarantees.
If any fail, keep the pilot manual. Record the capture time and digest
outside the inbox. For each offsite snapshot, compare both the updated
canary and the package list against those records. A new canary cannot prove
a particular app generated a new export.

For rollback, pause the sender. End any existing upload session and stop
`srv-phone.mount`. The chroot is now absent. Before rebooting, revoke access
by returning `modules.phoneBackup.publicKeyFile` to `null` through the
approved fleet procedure. Verify SSH no longer accepts the upload key
and the next verified Drive capture and its Claro copy omit the inbox. Retain the image, historical snapshots and escrow until
separate deletion approval.
