---
name: watch-upstream
description: "Add, track or retire a temporary workaround, override, patch or helper plugin for a missing fix in a Nix flake input."
---

# Track an upstream fix

For HTTP page changes use [manage-page-watchers](../manage-page-watchers/SKILL.md).
For a dependency issue, check upstream reports and the exact locked revision first.
Establish what behavior is missing and what would prove the workaround obsolete.

## Choose the lifecycle

Read the [watcher registry](../../../modules/aspects/upstream/watchers.json) and the
[readiness detector](../../../.github/scripts/upstream-readiness.py). Match one of
the existing modes.

- `notify-only` reports readiness for a change that needs human judgment. Keep
  permanent behavior in its owning aspect.
- `post-lock` allows automated cleanup after the fix reaches the pin. Put the
  removable change in `modules/aspects/upstream/<watcher>.nix`. Contribute through
  `provides` to an already included Den aspect. The flake discovers the file.
  Removing it must leave permanent defaults, roles and includes intact.

Record the input and mode in the registry. For a straightforward PR wait, add `repo`
and `pr`. Reserve custom detection for source, release or behavior checks. Explain
the reason in the workaround. Use existing readiness notifications instead of
creating an issue for each watcher.

## Prove both states

Use [fleet verification](../verify-fleet-change/SKILL.md) in a disposable checkout.
With the workaround present, exercise the reported failure and verify the fix on
affected hosts. For removable workarounds, then remove only the owned module. Inspect
the effective options or generated artifacts again.

When a fixed pin is available, build or run the replacement without the workaround
and verify the original behavior. If the pin still lacks the fix, report the
mechanical removal result and the untested behavior separately. A changed derivation
hash alone says nothing about equivalence.

## Diagnose cleanup

The [watch workflow](../../../.github/workflows/upstream-watch.yml) checks current
main. A merged PR can still be absent from the pin. Require commit ancestry or direct
evidence in the pinned source. Missing evidence must leave the watcher pending.

For a `PINNED-READY` removable fix, the
[publisher](../../../.github/scripts/upstream-publish.py) uses the GitHub App to
create or refresh a cleanup PR and arm auto-merge. The
[cleanup helper](../../../.github/scripts/upstream_cleanup.py) stages one deletion.
Check [candidate validation](../../../.github/scripts/upstream-validate.py) for the
actual package builds and host probes. Preserve reviewer edits. If branch ownership
or the candidate tree is uncertain, leave it for review.

Check required CI and approvals on the current head. Verify completion on main after
merge. For changes to detection or publication, run the relevant fixtures from the
repository root.

```sh
python3 .github/scripts/upstream-readiness.test.py
python3 .github/scripts/upstream-publish.test.py
```
