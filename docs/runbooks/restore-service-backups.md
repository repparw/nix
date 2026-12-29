---
type: Runbook
title: Restore service backups
description: Restore service data from exported backup paths.
when: Read when restoring service data from an exported backup.
resource: modules/aspects/backup.nix
tags: [runbook, recovery, services, backups]
---

# Restore service backups

Use [offsite host recovery](host-recovery.md) to inspect the snapshot and
restore into an empty scratch directory.

For Pi and Epsilon, choose the snapshot ID for one job (`offsite` or
`claro`). Check its archived `/var/lib/backup-exports/<job>.json` and
require a complete services export. Restore both trees from that ID into
empty private storage, even when recovering a single application.

- `/home/repparw/services` contains ordinary files, links and directory metadata.
- `/run/restic-backups-<job>/services` contains standalone SQLite files at
  the same relative paths. The original host no longer needs this directory.

Place each restored database at its corresponding service path. Preserve
the ownership and modes of the service directories. Stop if a destination
already exists, a parent is a symlink or a database is missing. Never merge
an old WAL into the standalone database. Check SQLite integrity and known
application records in isolation before using the assembled tree.

For snapshots with `/var/lib/services-backup`, restore that entire tree.
The relative `current` symlink needs its target directory. Check
`current/manifest.json` and recover from `current/services/<directory>`.
Older snapshots can use Pi’s `/var/lib/pi-services-backup/current` layout
or the original home path alone.

Get approval for the affected service and stop it before replacing live data.
Preserve numeric ownership, permissions and symlinks.

- For SQLite, move the old database and any matching `-wal`, `-shm` and
  `-journal` files aside together. Install the standalone snapshot without
  those files.
- For a database dump, import it with the database’s restore tool.
  Never copy it over the live data directory.

Restart the service and verify that it can read the restored data.
