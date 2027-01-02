---
name: fleet-operations
description: "Diagnose running NixOS hosts or perform authorized backups, restores, upgrades, rollback, storage cleanup or firmware maintenance."
---

# Operate the fleet

Identify the target hosts and inspect first. Diagnosis is read-only. Get authorization
for each state-changing operation, including service starts, restores and reboots.
Use [verify-fleet-change](../verify-fleet-change/SKILL.md) for proposed changes.
Read journals as the login user first. If access is denied in a noninteractive
session, use `sudo -n` and report any remaining permission gap.

- **Health.** Check Grafana and live failed units with `systemctl --failed`.
  If telemetry lags, compare the timestamp in `/var/lib/fleet-metrics/textfile/fleet-host.prom`
  with the [collector interval](../../../modules/aspects/monitoring-health.nix).
  Report stale, missing or unreachable data as unknown.
- **Offsite backup.** On the owning host inspect the timer and journal for
  `restic-backups-offsite`. For a requested run use
  `sudo systemctl start --wait restic-backups-offsite.service`. Confirm the run
  succeeded and produced a new snapshot. If [`verifiedDrive`](../../../modules/aspects/backup.nix)
  is enabled, that snapshot must carry `fleet-complete`. On hosts with exports,
  check `/var/lib/backup-exports/offsite.json` for [completeness](../../../docs/runbooks/fleet-operations.md#offsite-backup-coverage-and-consistency)
  from the same run.
- **Restore.** Rehearse [host recovery](../../../docs/runbooks/host-recovery.md)
  or [service restore](../../../docs/runbooks/restore-service-backups.md) in isolation
  before replacing live data.
- **Upgrade.** Confirm the intended revision reached `deploy` before running
  `sudo systemctl start nixos-upgrade.service`. Check for
  [automatic rollback](../../../docs/runbooks/fleet-operations.md#host-auto-upgrade).
  Report the active revision and application health per host.
- **Maintenance.** Check the host's retention policy and preserve rollback generations
  before cleanup. Inspect firmware with `fwupdmgr get-updates`. Treat refresh,
  installation and reboot as separate actions.
