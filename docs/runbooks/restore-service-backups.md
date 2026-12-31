---
type: Runbook
title: Restore service backups
description: Restore service data from exported backup paths.
when: Read when restoring service data from an exported backup.
resource: modules/aspects/backup.nix
tags: [runbook, recovery, services, backups]
---

# Restore service backups

[Restore one verified ID](host-recovery.md) into private scratch space.
For Pi and Epsilon require a complete services export. Place standalone databases
from `/run/restic-backups-offsite/services` (Drive or replica) or
`/run/restic-backups-claro/services` (direct Claro) at matching paths under
`/home/repparw/services` from that ID. Stop on missing databases, symlinked
parents or existing destinations. Preserve directory modes and numeric owners.
Verify SQLite integrity and known application records in isolation.

For older layouts restore all of `/var/lib/services-backup` so the `current`
link resolves. Check `current/manifest.json` and use `current/services/<directory>`.
Earlier Pi archives use `/var/lib/pi-services-backup/current` or the home path.

After approval stop the service. Move old SQLite files and their WAL, SHM and
journals aside together. Install standalone databases without sidecars.
Import dumps with the database tool. Preserve permissions, ownership and links.
Restart and verify application reads.
