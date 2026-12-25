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

A successful upload can contain an incomplete export. Check the export report
for the same run before pruning. If it is missing, stale or degraded on a host
with exports, preserve the last complete snapshot. Verify the affected
[service data](restore-service-backups.md) in isolation before replacing anything.

## Host auto-upgrade

Only CI should advance `deploy` to a validated revision. A host can build
locally while [prebuilds](main-package-prebuilds.md) are still running.
After a failed switch, check `journalctl -u nixos-upgrade -b` and the active
revision. [Rollback](../../modules/aspects/auto-upgrade.nix) protects remote
access. Verify application health separately, even if activation succeeded.

## Pi loses network access

Pi's Ethernet controller can stop transmitting while the link still reports
up. Check gateway reachability before ruling out a stall. Keep scatter-gather
disabled in [Pi's network configuration](../../modules/hosts/pi.nix) since
stalls have occurred with TSO alone disabled. Cycling the link can clear a stall.

## Storage and firmware safeguards

Preserve known bootable generations before cleanup. An interrupted Btrfs
balance can continue in the kernel. Check `btrfs balance status` on the
affected filesystem before retrying. Arrange [rescue access](host-persistence.md)
before changing storage or firmware. Generation rollback cannot fix either.
