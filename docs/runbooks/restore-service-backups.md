---
type: Runbook
title: Restore service backups
description: Restore service data from exported backup paths.
when: Read when restoring service data from an exported backup.
resource: modules/aspects/backup.nix
tags: [runbook, recovery, services, backups]
---

# Restore service backups

Service data and native exports live under `/home/containers/config/<service>`
(or the service's declared `modules.backup.paths`, such as
`/var/lib/wealthfolio-backup/current`). Pi and Epsilon back up
`/home/containers/config` directly. Alpha backs up the sibling
`containers/config` directory inside its read-only `/home` Btrfs snapshot.

Stop, restore, and restart operations change live state. Get explicit
authorization for the selected service before proceeding.

For services under `/home/repparw/services` on Pi and Epsilon, restore the
whole `/var/lib/services-backup` directory into an empty scratch location.
The relative `current` symlink selects the generation. Check its
`manifest.json` and use `current/services/<directory>` as the source.
Older snapshots can contain the live home path or Pi's earlier
`/var/lib/pi-services-backup/current` export.

1. Find the backup source and stop the affected service:

   ```sh
   printf 'Affected native container: ' >&2
   IFS= read -r service
   ls -lah /home/containers/config
   test -n "$service" && sudo systemctl stop "container@${service}.service"
   ```

   For native host services, use the service unit directly, for example
   `sudo systemctl stop miniflux.service`.

2. Restore the directory to the service's original bind mount with numeric
   owners, permissions and symlinks intact. For a staged SQLite database,
   move the existing database and its WAL, SHM and journal files aside
   together before installing the standalone snapshot. For database dumps, such as
   Miniflux's, restore through the database tooling. Do not copy the dump over
   the live data directory.

3. Start the service and inspect the logs:

   ```sh
   test -n "$service" && sudo systemctl start "container@${service}.service"
   test -n "$service" && journalctl -u "container@${service}.service" -b
   ```

## Related

- [Offsite host recovery](host-recovery.md)
