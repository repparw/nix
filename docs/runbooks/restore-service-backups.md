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

For `~/services`, restore the entire `/var/lib/services-backup` tree.
The relative `current` symlink needs its target directory. Check
`current/manifest.json` for the SQLite snapshots and recover files from
`current/services/<directory>`. Older backups may use the original home
path or Pi’s earlier `/var/lib/pi-services-backup/current` layout.

Get approval for the affected service and stop it before replacing live data.
Preserve numeric ownership, permissions and symlinks.

- For SQLite, move the old database and any matching `-wal`, `-shm` and
  `-journal` files aside together. Install the standalone snapshot without
  those files.
- For a database dump, import it with the database’s restore tool.
  Never copy it over the live data directory.
- Restore [Home Assistant](../../modules/aspects/services/homeassistant.nix)
  Marketplace components as writable directories under `custom_components`.
  Marketplace updates replace Nix symlinks with directories, so the next
  startup fails when Nix tries to recreate the links. Keep Python dependencies
  in `extraPackages` because Home Assistant runs with `--skip-pip`.
- When reusing [Miniflux’s existing PostgreSQL cluster](../../modules/aspects/services/miniflux.nix),
  keep `en_IE.UTF-8` available in the container. The cluster was initialized
  with that locale and rejects connections without it.

Restart the service and verify that it can read the restored data.
