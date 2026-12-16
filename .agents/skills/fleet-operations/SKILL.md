---
name: fleet-operations
description: "Inspect running fleet hosts, retained failures, backups or upgrades. Use for authorized live maintenance, deployment, rollback, storage cleanup or firmware work."
---

# Operate the running fleet

Identify the host, requested outcome and authorization boundary. For proposed changes
use [verify-fleet-change](../verify-fleet-change/SKILL.md). Inspect first. A
diagnosis request covers observation only. Starting a service, changing data,
upgrading, rolling back or rebooting requires authorization for that action.

## Inspect

Use `fleet commands --json` to confirm the installed command surface. Select the
probe that answers the question.

- `fleet debug <host>` collects a bounded diagnostic bundle. Report unreachable hosts
  and missing permissions as unknown.
- `fleet health probe` checks health. Use `--strict` for deployment readiness.
  Unrelated scheduled jobs and Grafana Cloud availability have separate failure
  signals. See [monitoring](../../../docs/runbooks/monitoring.md) for missing
  telemetry.
- For a
  [retained failure](../../../docs/runbooks/fleet-operations.md#retained-failures-and-health),
  inspect `/var/lib/fleet-unit-state/` on the owning host. A successful rerun clears
  the evidence. Resetting systemd's failed state does not. A missing success stamp
  leaves health unknown.
- `fleet backup status` checks the offsite service and timer. Verify
  [export coverage](../../../docs/runbooks/fleet-operations.md#offsite-backup-coverage-and-consistency)
  before calling a snapshot complete.

## Back up or restore

For an authorized offsite run on the owning host, check for overlapping state changes
first. After an OpenTofu apply, import or repair on Alpha, follow the
[state recovery procedure](../../../docs/runbooks/host-recovery.md#restore-the-opentofu-state).
Keep backup execution separate from the infrastructure operation.

```sh
sudo systemctl start --wait restic-backups-offsite.service
journalctl -u restic-backups-offsite.service -n 100 --no-pager
sudo cat /var/lib/backup-exports/offsite.json
```

Check the unit result, snapshot and matching export report for freshness and failed
producers. A degraded export can leave an uploaded snapshot incomplete. Preserve
earlier complete snapshots and the pruning safeguards.

Restore requires separate authorization. Use
[host recovery](../../../docs/runbooks/host-recovery.md) or
[service restoration](../../../docs/runbooks/restore-service-backups.md). Rehearse in
isolation before replacing live data.

## Upgrade or maintain

Check the
[CI-promoted revision](../../../docs/runbooks/fleet-operations.md#host-auto-upgrade)
on `deploy` against the intended change before an approved upgrade. On the selected
host run `sudo systemctl start nixos-upgrade.service`. Inspect
`journalctl -u nixos-upgrade -b --no-pager`, the active revision and service health.
Check for automatic rollback after activation or connectivity failures. Verify
affected applications independently. Manual rollback is a separate operation.

On Pi, preview retention with `pi-generation-retention plan`. Preserve protected
generations. Avoid `nix-collect-garbage -d`. For firmware, use `fwupdmgr get-updates`
to inspect available updates. Separate refresh, installation and restart from
ordinary deployment. Follow the
[storage and firmware safeguards](../../../docs/runbooks/fleet-operations.md#storage-and-firmware-safeguards)
before making changes.

Report each target, approved operation, observed before and after state, exit status,
missing evidence and recovery action. For upgrades include the actual revision
reached per host.
