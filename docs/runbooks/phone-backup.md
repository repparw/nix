---
type: Runbook
title: Rehearse and recover an encrypted S23 export
description: Test the Pi inbox, enroll a restricted sender after approval and recover without the phone.
when: Before enabling the pilot or recovering an S23 export.
resource: modules/aspects/phone-backup.nix
tags: [runbook, recovery, backups, pi]
---

# Rehearse and recover an encrypted S23 export

Pi [accepts](../../modules/aspects/phone-backup.nix) a dedicated upload key.
Start with a synthetic canary, then package IDs only. Use an empty directory
for each separately approved native export and test its import. Exclude parent folders,
keys, history and media. Private Android data and provider restores need
separate verification.

## Rehearse locally

Run the [offline drill](../../modules/_tests/phone-backup.sh) on x86-64 Linux
with KVM. It recovers two same-day revisions from each local repository
without the client profile or inbox.

```sh
nix build --no-update-lock-file --no-link -L .#legacyPackages.x86_64-linux.phone-backup-vm
```

## Enable only after approval

1. Verify Pi's dedicated ext4 NVMe with `findmnt --mountpoint /home/repparw`
   and `df -h /home/repparw`. Allow 1 GiB plus fleet headroom. Temporary files,
   old exports and filesystem overhead count toward this cap. Check both
   provider quotas separately for retained history.
2. Work in a private directory outside Git and sync. Set `repo` to the checkout
   and `client_dir` to an absolute app-private path (`$PWD/phone-profile` for
   rehearsal). Fetch rclone's P-384 host key through the pinned SSH connection.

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

3. Escrow `recovery.conf` encrypted outside the phone and Pi. Its password
   and salt are reversible. Keep all private files out of Git, Nix, logs
   and shares. Renew keys and crypt profiles per enrollment. Keep old recovery
   profiles while snapshots exist. Only `upload.pub` goes to Pi.

   Decrypt the dated `recovery.conf.age` from Alpha's `Documents/PhoneBackup-Recovery`
   or [its backup](host-recovery.md) with the rescue identity on private tmpfs.

   ```sh
   umask 077
   age -d -i "$identity" -o "$PWD/recovery.conf" "$recovery_envelope"
   export RECOVERY_CONFIG="$PWD/recovery.conf"
   ```

4. Set `modules.phoneBackup.publicKeyFile` to the dedicated public key's
   Nix path. Follow fleet review, build and deployment approval. Verify the
   client's pinned tailnet address. Before first use run as root on Pi.

   ```sh
   phone-backup-provision
   systemctl start srv-phone.mount
   systemctl start phone-storage-ready.service
   findmnt --mountpoint /srv/phone
   ```

   Stop on failure. Never reformat an image. A client can overwrite or delete
   inbox files even with SFTP restricted.

5. Use only `s23:`, never the underlying `pi:`. Keep the canary digest offline.

   ```sh
   mkdir synthetic
   printf '{"demo":"pilot-one"}\n' > synthetic/state.json
   sha256sum synthetic/state.json
   rclone --config "$client_dir/rclone.conf" copy synthetic s23:
   ```

   Only use copy. Deleting a source leaves the Pi copy intact. For same-size changes use
   distinct timestamps or filenames. Retry interrupted copies. Before a
   large retry check free space. Visible `*.partial` files are excluded but
   temporary names may be encrypted. Pause transfers, verify a restore and
   obtain approval before removing any confirmed leftovers.

## Check recovery without the sender

[Restore Pi](host-recovery.md) from each provider after an authorized backup.
If the inbox is absent check `srv-phone.mount` and `phone-storage-ready.service`.
The check cannot start a stopped volume. Failure blocks snapshot promotion.

With the escrowed `RECOVERY_CONFIG`, decrypt each isolated restore without the sender.

```sh
cd "$RESTORE_DIR/srv/phone/s23"
rclone --config "$RECOVERY_CONFIG" copy s23: ./recovered
sha256sum recovered/state.json
```

Require the changed canary's offline digest, readable JSON and a separate
app import rehearsal before relying on recovery. Do not reset the phone.

## Android acceptance and rollback

Before scheduling, test pinning, private keys, scoped sources, copy mode,
unmetered and charging constraints, reboot and offline retries with synthetic
files. Keep the pilot manual if any check fails. Record each package list's
capture time and digest outside the inbox. Verify it separately from the canary.

To roll back, pause the sender, end uploads and stop `srv-phone.mount`.
Before reboot, deploy `modules.phoneBackup.publicKeyFile = null` through
the approved process. Verify SSH rejects the key and both next recovery
points omit the inbox. Keep the image, history and escrow until deletion approval.
