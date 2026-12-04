---
name: watch-upstream
description: Track an upstream fix in this flake's inputs, prepare validated cleanup, and retire the workaround after its completion gates pass.
---

# Watch upstream

## Who does what

GitHub Actions detects upstream fixes and publishes cleanups. Watcher contracts live
in `modules/aspects/upstream/watchers.json`; `upstream-watch.yml` runs detection,
`lock-update.yml` owns lock publication and the atomic planner, and Pi owns
fleet deployment plus runtime readiness probes for host-owned watchers.
Before adding, changing, or retiring a watcher, read its [registry entry](../../../modules/aspects/upstream/watchers.json)
and the relevant detector, planner, publisher, or validation code.

## Where workaround code goes

Keep temporary workaround modules self-contained under
`modules/aspects/upstream/`. Contribute directly to an existing, included Den
aspect through `provides`; do not add the workaround's name to a default,
role, or permanent aspect's `includes` list. Keep permanent behavior outside
`upstream/` so retiring a workaround requires no permanent configuration edit.
The flake already discovers new module files.

## Verify before opening a PR

Before opening a PR that adds a workaround or watcher, verify both
sides of its lifecycle in a disposable worktree:

- With the workaround present, evaluate the affected NixOS or Home Manager
  options and test that the workaround actually fixes the problem. Build or
  exercise the affected package when evaluation alone is insufficient.
- Remove only `modules/aspects/upstream/<watcher>.nix` and inspect the
  resulting configuration on the affected hosts. Check relevant resolved
  options or generated entries rather than building an entire system just to
  compare configuration. Against a pin containing the upstream fix, build or
  exercise the replacement package and verify the intended behavior survives
  removal. Do not require derivation hashes or intentionally changed options
  to remain equal.
- If the upstream fix is not yet available, verify the single-file removal
  mechanically and record what can only be checked once the fixed pin exists.

These are case-by-case checks performed while preparing the PR, not a
requirement to add a custom CI job or permanent test for each watcher. State
what was verified and what remains untested in the PR description.

## Register the watcher

Register the watcher's input and lifecycle mode in `modules/aspects/upstream/watchers.json`.
For plain PR waits, declare `repo` and `pr` directly in `watchers.json` (no Python detector needed),
and optionally set `"coupling": "bundle"` for ungated PR waits so `lock-update.yml` drops the file
atomically once `PINNED-READY`. Add a Python detector in `.github/scripts/upstream-readiness.py` only
for non-PR or custom source/release checks. Keep the reason for the workaround in its source file.
Use `coupling: apply` when a workaround must be removed with a lock update.
The planner must include the cleanup with the candidate or block publication.
Do not open a per-watcher tracker issue: ready notices go to the run
summary and, once per status change, to the fleet Discord channel through the
approved bot identity.

Detectors in `.github/scripts/upstream-readiness.py` read the
checked-out `main` pins, never publish, and fail closed when evidence is
unavailable. Distinguish waiting, merged-not-pinned, pinned-ready, and
completed. A version or release date alone never proves a fix: require commit
ancestry (`merge_base_commit.sha` equals the fix commit) or verify the exact
selected source or behavior.

## Clean up and retire

Each removable watcher owns `modules/aspects/upstream/<watcher>.nix`.
The generic cleanup operation stages one `git rm` and checks the exact
candidate tree. Do not add per-watcher deletion tests or stored patch files.
Keep upstream-readiness checks and existing cleanup-candidate validation.
Do not edit permanent defaults,
roles, or owner aspects. If the file or candidate changed since publication,
require review rather than overwriting it. Cleanup-candidate CI evaluates
affected host configuration and gates on real package builds in
`upstream-validate.py`, not configuration stubs. Reuse an existing cleanup
PR without overwriting reviewer changes.
Dispatch CI on the exact SHA; bot-token pushes do not start workflows. Judge
completion on current `main`, never a mutable checkout. Merge only after the
required checks pass on the exact SHA, the branch is current with `main`,
and approval checks pass. Require review if branch ownership is uncertain.

Retire a host-owned watcher only when its documented runtime completion
condition is proven. Verify the replacement's live CI run and completion
checks before disabling a timer or closing a superseded draft. When changing
detection, publication, or planning, run the affected fixtures under
`.github/scripts/` (`upstream-readiness.test.py`, `upstream-publish.test.py`,
and `upstream-plan.test.py`). For runtime inspection or deployment, use
[fleet-operations](../fleet-operations/SKILL.md).
Register every PR you work on in T3 Code.
