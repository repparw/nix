---
type: Runbook
title: Obsidian vault bisync recovery
description: Recover the Obsidian vault sync after a failed bisync run without losing vault copies or listing state.
when: Read when the Obsidian vault sync stops or a manual resync is needed.
resource: modules/aspects/obsidian.nix
tags: [runbook, recovery, obsidian, bisync, rclone]
---

# Obsidian vault bisync recovery

Check `journalctl --user -u obsidian-bisync.service` and the [sync paths](../../modules/aspects/obsidian.nix).
Pause edits and stop the timer and service. Preserve both vault copies and
`~/.local/state/rclone/obsidian-bisync`. For [offsite recovery](host-recovery.md)
take both listings and the vault from one Alpha snapshot. It may capture a
sync in progress. [Reconcile](https://rclone.org/bisync/) both copies, including
later remote changes. Verify an incremental run before restarting the timer.
