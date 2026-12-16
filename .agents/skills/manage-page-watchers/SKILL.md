---
name: manage-page-watchers
description: "Add or debug Epsilon's HTTP page watchers, runtime overrides, silent baselines and queued Discord deliveries."
---

# Manage Epsilon page watchers

For a flake dependency fix use [watch-upstream](../watch-upstream/SKILL.md). For a
page change, distinguish a tracked
[default](../../../modules/aspects/services/automations/_package.nix) from a live
override. Use [fleet-operations](../fleet-operations/SKILL.md) for authorized host
work. Starting `urlwatch.service` can deliver every pending report, even if the
current page check fails.

## Configure and verify

The runtime array at `/home/containers/config/automations/change-watchers.json` must
exist. Keep `[]` when empty. A matching slug replaces the entire default. Use
`{"slug":"example","enabled":false}` to disable one. Removing the override restores
its default.

Keep each active visible URL unique and stable. It identifies the cache entry. Use
`fetchUrl` for a different request target. Keep credentials out of URLs, fixtures and
reports.

Check the [runner](../../../modules/aspects/services/automations/watch.py) for
supported extraction modes. An incomplete page must make the extractor fail without
printing a value. Add valid and malformed fixtures. Exercise the packaged runner with
loopback pages and stubbed Discord from the repo root.

```sh
nix build --no-link --no-update-lock-file -L .#checks.x86_64-linux.automations
```

## Diagnose a missing or repeated message

- A new location's first successful observation is silent. After three consecutive
  failures urlwatch reports an error. Preserve `cache.db` across parser repairs. The
  old `change-detection-state.json` is rollback state.
- The runner queues a report before advancing the cache. Check for private
  `pending-*.txt` files and the service's journal. A delivery failure retains the
  file for retry. Preserve it and redact its contents.
- If Discord accepted a post before the file was removed, a retry can repeat it.
  Check delivery evidence before triggering another run.
