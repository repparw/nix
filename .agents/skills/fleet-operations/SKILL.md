---
name: fleet-operations
description: Inspect and operate the running NixOS fleet. Use for host diagnostics, retained failures, backup checks and manual runs, or live upgrades/rollbacks.
---

# Fleet operations

Use this skill for **live** fleet operations. For proposed configuration
changes and pre-deployment evaluation, use
[verify-fleet-change](../verify-fleet-change/SKILL.md).

## Inspect

Discover installed commands with `fleet commands --json`:

```sh
fleet health probe [--strict]
fleet backup status
fleet debug <host>
```

- `--strict` checks deployment readiness; it does not require Grafana Cloud
  availability or unrelated scheduled jobs to pass.
- Report unreachable hosts, missing telemetry, or permission-limited checks as
  _unknown_, not passing. See [monitoring](../../../docs/runbooks/monitoring.md)
  for missing telemetry.
- Retained scheduled-job failures live in `/var/lib/fleet-unit-state/` on the
  owning host until the job succeeds. `systemctl reset-failed` does not clear
  that evidence, and a missing success stamp means the job has never been
  observed succeeding.

## Backups and restores

On the owning host, when a manual run is requested:

```sh
sudo systemctl start --wait restic-backups-offsite.service
journalctl -u restic-backups-offsite.service -n 100 --no-pager
sudo cat /var/lib/backup-exports/offsite.json
```

- An uploaded Restic snapshot does not guarantee a complete application backup:
  failed or degraded exports mark the report incomplete and block pruning,
  leaving earlier complete snapshots intact.
- Helium restores require signing into websites again.
- After an OpenTofu state change on Alpha, follow
  [state backup](../../../docs/runbooks/host-recovery.md#restore-the-opentofu-state).
- For restores, follow [host recovery](../../../docs/runbooks/host-recovery.md)
  or [service restore](../../../docs/runbooks/restore-service-backups.md) and
  prefer isolated rehearsal over overwriting live state.

## Upgrades and storage gotchas

- Hosts pull CI-promoted `deploy` via `nixos-upgrade.service`
  (`modules/aspects/auto-upgrade.nix`). Promotion does not wait for Cachix, so
  a cache miss can build locally.
- A failed activation or `sshd`/`tailscaled` check triggers live-switch
  rollback; inspect `journalctl -u nixos-upgrade -b --no-pager` and
  `fleet debug <host>`. Manual trigger: `sudo systemctl start nixos-upgrade.service`;
  manual rollback: `nixos-rebuild switch --rollback`.
- An interrupted Btrfs balance can continue in the kernel; inspect the device
  before retrying.
- Firmware updates and storage repartitioning cannot be repaired by a NixOS
  generation rollback; preserve a console/rescue path and follow
  [host persistence](../../../docs/runbooks/host-persistence.md).
