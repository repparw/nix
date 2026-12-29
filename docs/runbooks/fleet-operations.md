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
Protect any such snapshot needed for recovery before the next successful
run rotates failed attempts. Untagged history needs separate review.

Check the export report for the same run before pruning. If it is missing,
stale or degraded, preserve the last complete snapshot. Verify the affected
[service data](restore-service-backups.md) in isolation before replacing anything.

## Cut over to Claro replication

Keep direct jobs running until both restores pass and cutover is approved.
Stage the producer changes separately so they can publish complete Drive
IDs while legacy Claro still runs. Never deploy the final topology first.

1. Verify free quota for an independent seed, growth and repacking. Keep
   legacy repositories intact. Obtain extra capacity if the seed cannot fit.
2. Provision `secrets/epsilon/replica.sops.yaml` with a distinct
   `claroReplicaPassword` and `replicaRcloneConfig`. Test provider permissions
   with dedicated accounts. Require read-only Drive access to the encrypted
   backup subtree and write access confined to the new Claro repositories.
   A client-side path prefix cannot enforce this. Verify offline key recovery.
3. After approval, bootstrap each **empty** destination once from a trusted
   shell using the matching credentials. Use the full promoted ID from the
   successful run. Avoid concurrent Drive maintenance with lockless reads.

```sh
src="rclone:gd-crypt:restic/$host"
dst="rclone:claro:restic-v2/$host"
restic -r "$dst" --password-file "$dst_pass" init --no-lock \
  --from-repo "$src" --from-password-file "$src_pass" --copy-chunker-params
restic -r "$dst" --password-file "$dst_pass" copy --no-lock \
  --from-repo "$src" --from-password-file "$src_pass" "$id"
```

4. Compare original ID, host, tree, tags and time. Follow [host recovery](host-recovery.md)
   on each side with the other provider unavailable. Test real application
   reads and a second incremental copy before retiring the direct jobs.
5. In Grafana Cloud alert per expected source on
   `time() - fleet_backup_replica_timestamp_seconds{source="pi"} > 129600`
   and `absent(fleet_backup_replica_timestamp_seconds{source="pi"})`, substituting
   each host. Exercise failure delivery. A Drive outage blocks new replicas.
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
