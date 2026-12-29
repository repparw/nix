---
type: Runbook
title: Fleet failure and recovery constraints
description: Safety rules for interpreting fleet failures, backups, deployments and storage cleanup.
when: Read when investigating a deployment failure, an incomplete backup, or a risky maintenance action. Use the fleet-operations skill for normal commands.
resource: modules/aspects/auto-upgrade.nix
tags: [runbook, recovery, backups, deployments, pi, alpha, epsilon]
---

# Fleet failure and recovery constraints

Use the [fleet operations skill](../../.agents/skills/fleet-operations/SKILL.md)
for routine commands. Treat missing or stale [telemetry](monitoring.md) as unknown.

## Offsite backup coverage and consistency

A successful upload can contain an incomplete export. Keep the last
verified snapshot tagged `pre-migration` during a change of backup layout.
A failed upload or repository check can leave a `fleet-incomplete` snapshot.
Protect any failed attempt needed for recovery before the next successful
capture rotates it. Untagged history needs separate review. Confirm the
archived export report for the chosen ID and verify the affected
[service data](restore-service-backups.md) in isolation.

Leave normal Restic locks enabled on both repositories. On contention,
let the bounded retry finish. If a unit fails, check the lock owner and
the failed unit before retrying. Never force an unlock to make a copy run.
After a hard interruption the next run asks Restic to remove stale locks on
both sides. A failed copy or check leaves the last verified replica timestamp
unchanged. Drive holds historical recovery points. Claro keeps the two most
recent verified copies plus protected checkpoints to limit quota use.

## Cut over to Claro replication

Keep direct jobs running until both restores pass and cutover is approved.
Stage the producer changes separately so they can publish complete Drive
IDs while legacy Claro still runs. Never deploy the final topology first.

1. Verify free quota for an independent seed, growth and repacking. Keep
   legacy repositories intact. Obtain extra capacity if the seed cannot fit.
2. Provision `secrets/epsilon/replica.sops.yaml` with a distinct
   `claroReplicaPassword` and `replicaRcloneConfig`. Restrict Claro writes
   to the new repositories. Verify offline key recovery.
3. Use a dedicated Google OAuth identity with a write-capable scope.
   Grant Viewer on the encrypted backup folder and elevated access only
   on each encrypted `locks/` child. Locate each child using
   `rclone backend encode gd-crypt: "restic/$host/locks"` with the producer's
   config. Keep the same crypt root and password. A folder ID is only a
   starting path. Never reuse the personal token. A read-only OAuth scope
   cannot create locks. Epsilon root still controls the producer credentials
   on that host.
4. **Block cutover until the live provider permissions pass.** On authorized
   disposable objects under the same ACLs, verify reads, denied sibling
   access and denied create, overwrite and delete outside `locks/`. Hold a
   copy through a lock refresh, verify conflicting retention is refused on
   both sides and confirm lock removal after exit. Repeat after killing the
   test copy with SIGKILL. Check that the replica can remove its own stale
   locks, that each account can resume after the other leaves a stale lock,
   and that lock churn does not exhaust the account's trash quota. Repeat
   for each host.
   If a provider cannot enforce this boundary, keep the direct jobs.
5. After approval, bootstrap each **empty** destination once from a trusted
   shell with the replica config. Use the full promoted ID from the
   successful run. Check available space again before copying.

```sh
src="rclone:gd-crypt:restic/$host"
dst="rclone:claro:restic-v2/$host"
restic -r "$dst" --password-file "$dst_pass" init \
  --from-repo "$src" --from-password-file "$src_pass" --copy-chunker-params
restic -r "$dst" --password-file "$dst_pass" copy --retry-lock=10m \
  --from-repo "$src" --from-password-file "$src_pass" "$id"
```

6. Compare original ID, host, tree, tags and time. Follow [host recovery](host-recovery.md)
   on each side with the other provider unavailable. Test real application
   reads and a second incremental copy before retiring the direct jobs.
7. In Grafana Cloud alert per expected source on
   `time() - fleet_backup_replica_timestamp_seconds{source="pi"} > 129600`
   and `absent(fleet_backup_replica_timestamp_seconds{source="pi"})`, substituting
   each host. Allow a reboot grace period for absent timestamps and test
   failure delivery. A Drive outage blocks new replicas.
   Recover from Claro independently. For rollback use the previous configuration
   and credentials, preserving both repository generations. Retiring legacy
   history requires separate approval.

## Host auto-upgrade

Only CI should advance `deploy` to a validated revision. A host can build
locally while [prebuilds](main-package-prebuilds.md) are still running.
After a failed switch, check `journalctl -u nixos-upgrade -b` and the active
revision. [Rollback](../../modules/aspects/auto-upgrade.nix) protects remote
access. Verify application health separately, even if activation succeeded.

## Storage and firmware safeguards

Preserve known bootable generations before cleanup. An interrupted Btrfs
balance can continue in the kernel. Check `btrfs balance status` on the
affected filesystem before retrying. Arrange [rescue access](host-persistence.md)
before changing storage or firmware. Generation rollback cannot fix either.
