---
name: manage-page-watchers
description: Add or debug HTTP page watchers, runtime overrides, silent baselines and failed Discord deliveries on Epsilon.
---

# Manage page watchers

For upstream dependency fixes, use [watch-upstream](../watch-upstream/SKILL.md).

## Change a watcher

Edit the [defaults](../../../modules/aspects/services/automations/_package.nix)
or the runtime array in `/home/containers/config/automations/change-watchers.json`.
Keep the file in place with `[]` when there are no overrides. An entry replaces
the entire default with the same slug. Use `{"slug":"example","enabled":false}`
to disable one. Removing that override restores the default.

Keep the visible URL stable. urlwatch uses it for cache identity, so two
active jobs must have distinct visible URLs. Set `fetchUrl` when the request
target differs. Keep credentials out of reports and URLs.

Require extractors to exit nonzero without printing a value on incomplete
pages. Add malformed and successful fixtures. Run the packaged command with
loopback pages and stub Discord through the flake check.

```sh
nix build --no-link --no-update-lock-file -L .#checks.x86_64-linux.automations
```

## cve.now watcher

`cve-now-fleet-critical` polls cve.now's `critical,kev` JSON feed through
`extract-cve-now.py`. cve.now does not map nixpkgs versions, so a match is a
disclosure hint, not a version-impact verdict. Keep `FLEET_PATTERNS` limited to
software actually deployed; the unfiltered feed is dominated by unrelated
kernel, browser, and enterprise entries. Add products that share a fleet
keyword but are not deployed to `NON_FLEET_PATTERNS`. cve.now appends a
modification timestamp to updated feed ids, so the extractor keys on
`_cve_now.id`. The feed is capped at 200 entries sorted by modification time,
so an old match aging out can appear as a removal in a later report.

## Diagnose delivery

The first successful observation of a new location is silent. The old
`change-detection-state.json` remains available for rollback. Preserve
`cache.db` when correcting a parser so changes remain visible.

After three consecutive failures, urlwatch reports the error to Discord.
A failed Discord post leaves a private `pending-*.txt` report for the next
run. Preserve these files. A restart after Discord accepts a message but
before the file is removed can repeat that message.

Use [fleet-operations](../fleet-operations/SKILL.md) for authorized live
checks. Starting the service can deliver every queued report.
