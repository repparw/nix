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

Alpha uses a read-only Btrfs snapshot so SQLite databases and their WAL files
come from the same point in time. See [host recovery](host-recovery.md) for
archive paths and SQLite recovery. Helium coverage includes bookmarks and
sessions. Expect to sign in to websites again after restoring Helium.

The Nix configuration and export scripts define backup selection and behavior.
Use [host recovery](host-recovery.md) and
[service restoration](restore-service-backups.md) to recover data.

## Host auto-upgrade

Hosts trust the `deploy` branch. Only CI should advance it to a validated
commit on `main`. Promotion does not wait for Cachix because `main-packages`
filters pushes by path and starts after lock updates finish. A cache miss
can make a host build locally.

A failed activation or `sshd`/`tailscaled` health check triggers live-switch
rollback. Investigate application failures separately.

Inspect a host's upgrade log after a failure:

```sh
journalctl -u nixos-upgrade -b --no-pager
fleet debug alpha
```

The [verification skill](../../.agents/skills/verify-fleet-change/SKILL.md)
does not change live hosts.

## Storage and firmware safeguards

Hosts use `programs.nh.clean` for bounded generation retention (daily `--keep 3`
on Pi, daily `--keep 5` on Epsilon, weekly `--keep-since 21d --keep 5` by
default), which preserves active and booted generations. Before an authorized
cleanup, measure retained generations and `journald` usage, then preview with
`nh clean all --dry`; do not use `nix-collect-garbage -d`, which bypasses that
policy. Local generation retention and `journald` caps only manage host disk
space and are separate from offsite Restic backup pruning.
An interrupted Btrfs balance can continue in the kernel; inspect the device
before retrying.

Firmware updates and storage repartitioning are separate maintenance
operations. A NixOS generation rollback cannot repair a missing filesystem
or an unbootable initrd. Preserve a tested console/rescue path and follow
[host persistence](host-persistence.md) before modifying storage.
