---
type: Runbook
title: Restore service backups
description: Restore service data from exported backup paths.
when: Read when restoring service data from an exported backup.
resource: modules/aspects/backup.nix
tags: [runbook, recovery, services, backups]
---

# Restore service backups

Service backup exports are gathered under `modules.services.backupDir`, which
defaults to `/home/containers/backup`. Most service backup paths are read-only
bind mounts from `/home/containers/config`. Alpha backs up the declared
export mounts. Placing a migration copy beside them does not archive it.

Stop, restore, and restart operations change live state. Get explicit
authorization for the selected service before proceeding.

1. Find the backup source and stop the affected service:

   ```sh
   printf 'Affected native container: ' >&2
   IFS= read -r service
   ls -lah /home/containers/backup
   test -n "$service" && sudo systemctl stop "container@${service}.service"
   ```

   For native host services, use the service unit directly, for example
   `sudo systemctl stop miniflux.service`.

2. Restore into the live config path under `/home/containers/config/<service>`.
   Keep the owners, modes, and existing path layout. For database dumps, such as
   Miniflux's, restore through the database tooling. Do not copy the dump over
   the live data directory.

3. Start the service and inspect the logs:

   ```sh
   test -n "$service" && sudo systemctl start "container@${service}.service"
   test -n "$service" && journalctl -u "container@${service}.service" -b
   ```

## Related

- [Offsite host recovery](host-recovery.md)
