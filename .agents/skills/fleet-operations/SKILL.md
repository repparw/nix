---
name: fleet-operations
description: "Diagnose running NixOS hosts or perform authorized backups, restores, upgrades, rollback, storage cleanup or firmware maintenance."
---

# Operate the fleet

Identify the target hosts and inspect first. Diagnosis is read-only. Get authorization
for each state-changing operation, including service starts, restores and reboots.
Use [verify-fleet-change](../verify-fleet-change/SKILL.md) for proposed changes.

- **Health.** Check Grafana and live failed units with `systemctl --failed`.
  If telemetry lags, compare the timestamp in `/var/lib/fleet-metrics/textfile/fleet-host.prom`
  with the [collector interval](../../../modules/aspects/monitoring-health.nix).
  Report stale, missing or unreachable data as unknown.
- **Offsite backup.** On the owning host inspect the timer and journal for
  `restic-backups-offsite`. For a requested run use
  `sudo systemctl start --wait restic-backups-offsite.service`. Confirm the new
  snapshot. On hosts with exports, check `/var/lib/backup-exports/offsite.json` for fresh, complete
  exports. Failed exports block pruning even if the upload succeeds. A missing
  success stamp means no successful run has been observed.
- **Restore.** Rehearse [host recovery](../../../docs/runbooks/host-recovery.md)
  or [service restore](../../../docs/runbooks/restore-service-backups.md) in isolation
  before replacing live data.
- **Upgrade.** Confirm the intended revision reached `deploy` before running
  `sudo systemctl start nixos-upgrade.service`. Check
  `journalctl -u nixos-upgrade -b` for rollback after activation, SSH or
  Tailscale failures. A cache miss can trigger a local build.
  Report the active revision and application health per host.
- **Maintenance.** Check the host's retention policy and preserve rollback generations
  before cleanup. On Pi, use `pi-generation-retention plan` before cleanup.
  Direct garbage collection bypasses these protections. Check for an active
  Btrfs balance before retrying one. Keep a tested rescue path before
  [storage changes](../../../docs/runbooks/host-persistence.md). Inspect firmware with `fwupdmgr get-updates`. Treat refresh,
  installation and reboot as separate actions.
