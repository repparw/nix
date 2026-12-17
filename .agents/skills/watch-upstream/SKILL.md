---
name: watch-upstream
description: "Add, track or retire a temporary workaround, override, patch or helper plugin for a missing fix in a Nix flake input."
---

# Track an upstream fix

For a dependency issue, check upstream reports and the exact locked revision first.
Establish what behavior is missing and what would prove the workaround obsolete.

## Register a removable workaround

Each [registry entry](../../../modules/aspects/upstream/watchers.json) authorizes
automatic cleanup of one matching `modules/aspects/upstream/<watcher>.nix` file.
Contribute through `provides` to an already included Den aspect. Explain the reason
in that file. Keep permanent behavior in its owning aspect so deleting the file
leaves defaults, roles and includes intact.

When the locked input exposes a reliable signal, let Nix select the fallback.
Check packages on `prev` and probe options without importing the backport itself.
A version change can stop a patch applying without proving the fix landed.
Use a build or behavior check for that distinction.

Record the locked input. For a straightforward PR wait, add `repo` and `pr`.
Use a custom [detector](../../../.github/scripts/upstream-readiness.py) only when
the pinned source or behavior needs additional checks. Track migrations requiring
human judgment outside the cleanup registry.

## Prove both states

Use [fleet verification](../verify-fleet-change/SKILL.md) in a disposable checkout.
With the workaround present, exercise the reported failure and verify the fix on
affected hosts. Then remove only the owned module and inspect the effective options
or generated artifacts again.

When a fixed pin is available, build or run the replacement without the workaround
and verify the original behavior. If the pin still lacks the fix, report the
mechanical removal result and the untested behavior separately. A changed derivation
hash alone says nothing about equivalence.

## Diagnose cleanup

The [watch workflow](../../../.github/workflows/upstream-watch.yml) checks current
main. A merged PR can still be absent from the pin. Require commit ancestry or direct
evidence in the pinned source. Missing evidence must leave the watcher pending.

For a `PINNED-READY` fix, the
[publisher](../../../.github/scripts/upstream-publish.py) uses the GitHub App to
create or refresh a cleanup PR and arm auto-merge. It verifies existing branches
against the same single-file deletion it commits through a temporary Git index.
Keep behavioral checks in the owning aspect. For a native package build, check
[the build planner](../../../.github/scripts/extra-builds.mjs) on both the pin
change and the deletion. Preserve reviewer edits. If branch ownership or the
candidate tree is uncertain, leave it for review.

Check required CI and approvals on the current head. Verify completion on main after
merge. For changes to detection or publication, run the relevant fixtures from the
repository root.

```sh
python3 .github/scripts/upstream-readiness.test.py
python3 .github/scripts/upstream-publish.test.py
```
