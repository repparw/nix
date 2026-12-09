---
type: Runbook
title: Fleet failure and recovery constraints
description: Safety rules for interpreting fleet failures, backups, deployments and storage cleanup.
when: Read when investigating a deployment failure, an incomplete backup, or a risky maintenance action. Use the fleet-operations skill for normal commands.
resource: modules/aspects/auto-upgrade.nix
tags: [runbook, recovery, backups, deployments, pi, alpha, epsilon]
---

# Fleet failure and recovery constraints

Normal operations belong in the [fleet-operations skill](../../.agents/skills/fleet-operations/SKILL.md).
Implementation belongs in [auto-upgrade.nix](../../modules/aspects/auto-upgrade.nix)
and the owning Nix modules. This page records failure semantics that cannot
safely be inferred from a successful exit code or a Nix generation.

## Retained failures and health

A failed scheduled job leaves evidence in `/var/lib/fleet-unit-state/` until
the job succeeds. `systemctl reset-failed` does not clear that evidence.
A missing success stamp means the job has never been observed succeeding,
not that it is healthy.

`fleet health probe --strict` measures deployment readiness; it does not
require Grafana Cloud availability or unrelated scheduled jobs to pass.
Missing telemetry and unreachable hosts are _unknown_, not green. Consult
[monitoring](monitoring.md) before deciding an alert has been resolved.

## Offsite backup coverage and consistency

A successful Restic upload does not guarantee a complete application restore.
Failed or degraded exports must not allow retention pruning. Earlier complete
Restic snapshots remain available even when an export fails.

Alpha backs up curated ordinary home files directly, but live SQLite databases
need consistent snapshots because their WAL files may contain committed changes.
SQLite snapshots use tmpfs to avoid unnecessary SSD writes; they disappear on
reboot. If a database cannot be refreshed, the backup may contain a last
verified copy or omit it and is reported as degraded. The normal daily backup
schedule provides the next attempt.

OpenTofu state is read live, so avoid overlapping a manual state change with a
backup. Helium intentionally excludes cookies, caches, and tracking state:
restoring its selected files will not restore website logins.

The Nix configuration and export scripts define backup selection and behavior.
Use [host recovery](host-recovery.md) and
[service restoration](restore-service-backups.md) to recover data.

## Host auto-upgrade and recovery

Each host runs `nixos-upgrade.timer` (03:30 + up to 10min jitter). Its
`ExecCondition` resolves `github:repparw/nix/main`, checks that the exact SHA
passed `ci.yml`, skips if the host is already at that revision, and pins the
verified SHA in `/run/nixos-upgrade-target-rev` for `nixos-rebuild build`.

`system.autoUpgrade.rollback` activates live switches via `test` under an
independent transient rollback guard (`timeout = "60s"`), verifies `sshd` and
`tailscaled`, and only then commits the generation to the system profile and
bootloader. Headless servers (`pi`, `epsilon`) reboot into new kernels/initrds
within `rebootWindow` (`03:00`–`05:00`); `alpha` stays on live switches with
manual reboots. Application failures are monitored independently and
investigated, not automatically rolled back.

Inspect a host's upgrade log after a failure:

```sh
journalctl -u nixos-upgrade -b --no-pager
fleet debug alpha
```

If automatic rollback cannot restore an earlier generation, follow
[manual rollback](update-rollback.md). The [verification skill](../../.agents/skills/verify-fleet-change/SKILL.md)
does not change live hosts.

## Storage and firmware safeguards

Pi's generation cleanup protects active, selected and controller-rooted
rollback systems. Use `pi-generation-retention plan` before an authorized
cleanup, not `nix-collect-garbage -d`, which bypasses that policy.
An interrupted Btrfs balance can continue in the kernel; inspect the device
before retrying.

Firmware updates and storage repartitioning are separate maintenance
operations. A NixOS generation rollback cannot repair a missing filesystem
or an unbootable initrd. Preserve a tested console/rescue path and follow
[host persistence](host-persistence.md) before modifying storage.
