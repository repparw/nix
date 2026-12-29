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

Protect the last verified ID with `pre-migration` before changing layouts.
Preserve needed failed attempts before the next success rotates them. Never
force unlock. A Drive outage stops new copies. Use [host recovery](host-recovery.md)
to verify either repository independently.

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
