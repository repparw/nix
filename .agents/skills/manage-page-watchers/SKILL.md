---
name: manage-page-watchers
description: Add, change, or troubleshoot web-page change detection in the fleet automations service (urlwatch), including filter extractors, runtime extra jobs, cache baselines, and Discord/webhook notifications.
---

# Manage page watchers

Use this for HTTP page-change watchers. The engine is
[urlwatch](https://urlwatch.readthedocs.io/); jobs are declared in Nix and
run by the `urlwatch.service` on epsilon. For upstream dependency fixes and
for retiring workarounds, use [watch-upstream](../watch-upstream/SKILL.md).

## Edit and validate

Jobs live in `jobsFile` in
[automations.nix](../../../modules/aspects/services/automations.nix): `name`,
`url`, optional `user_visible_url`, and a `filter` pipeline that reduces the
page to the value worth diffing. Keep the job name and URL stable; the
urlwatch cache in the state directory keys baselines by job location, so a
changed URL baselines silently on the next run.

Prefer built-in filters (`grep`, `html2text`, `css`, `xpath`). When the value
needs real parsing, add a `shellpipe` extractor script beside the existing
[8BitDo extractor](../../../modules/aspects/services/automations/extract-8bitdo.py)
and
[NixOS release extractor](../../../modules/aspects/services/automations/extract-nixos-release.py):
read HTML on stdin, print normalized plain text (one value or one item per
line), and exit nonzero without printing a value when the content is missing.
Failures become urlwatch ERROR reports instead of made-up values.

Run the tests from the repository root:

```sh
python3 modules/aspects/services/automations/test_extractors.py
python3 modules/aspects/services/automations/test_notify.py
python3 modules/aspects/services/automations/test_urlwatch.py
```

`test_notify.py` stubs Discord and captures webhooks locally;
`test_urlwatch.py` needs a `urlwatch` binary on PATH. The flake check
`checks.<system>.automations` runs all three. Use
[verify-fleet-change](../verify-fleet-change/SKILL.md) for generated
configuration and builds, then [fleet-operations](../fleet-operations/SKILL.md)
for an authorized live run. A live run posts to the real sinks; local
fixtures do not.

## Delivery: Discord and webhooks

The shell reporter runs
[notify.py](../../../modules/aspects/services/automations/notify.py). Discord
delivery uses the shared `discord-notify` binary from
[lib.nix](../../../modules/_services/lib.nix), truncated to Discord's limit.
Each configured webhook URL receives a Sidetone-shaped JSON POST
(`{"title", "body", "url"}` plus an `Idempotency-Key` header; see the
[Sidetone docs](https://sidetone.page/docs)). That shape is also what
Sidetone's generic webhook endpoint reads best-effort from other tools.

Webhook URLs come from the env file wired on epsilon
(`modules.automations.envFile`, backed by the `automationsEnv` sops secret):
set `SIDETONE_WEBHOOK_URL=` to a service webhook URL from
<https://sidetone.page>, or `AUTOMATIONS_WEBHOOK_URLS=` to a space- or
comma-separated URL list. Edit
[secrets/automations-epsilon.sops.yaml](../../../secrets/automations-epsilon.sops.yaml),
activate epsilon, and the next timer run picks the values up. Empty values
disable webhook delivery. Webhook URLs are credentials and must never be
logged; the notifier reports only the webhook index on failure.

## Runtime extra jobs and baselines

State lives in `/home/containers/config/automations/`. To watch a page
without a redeploy, drop urlwatch YAML job documents into
`extra-jobs.yaml` there; the service wrapper appends them after the built-in
jobs on every run. Delete the file (or the entry) to retire them.

Baselines are the urlwatch cache (`cache.db` in the same directory). New
jobs baseline silently (`display.new` is false). Deleting `cache.db` resets
every baseline; the next run re-baselines without notifying. The retired
`change-watchers.json` and `change-detection-state.json` files are no longer
read and can be deleted after migration.

A fetch or extractor failure reports as an ERROR after three consecutive
tries (`job_defaults.max_tries`) to the journal and the notification sinks,
while the service still exits 0. Diagnose from the ERROR report text: fix
the extractor or URL in Nix, or narrow the filter, rather than editing the
cache. Preserve existing baselines when correcting a parser; a corrected
extractor that changes its output format counts as a change and notifies
once with the diff.
