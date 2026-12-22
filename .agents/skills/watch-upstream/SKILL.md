---
name: watch-upstream
description: "Add, track or retire a temporary workaround for a fix missing from a pinned Nix flake input."
---

# Track an upstream fix

Confirm the gap at the locked revision. When possible, let Nix select the fallback
by checking packages on `prev` or probing upstream options without the backport.

Register only fixes safe to remove automatically. Each [watcher](../../../modules/aspects/upstream/watchers.json)
authorizes deletion of `modules/aspects/upstream/<watcher>.nix`. Keep the workaround
and its rationale there. Keep permanent behavior in the owning aspect.

Record `input`. For a PR against that input, add `repo` and `pr`. Use a
[custom detector](../../../.github/scripts/upstream-readiness.py) only when
PR ancestry cannot establish readiness. Leave cleanup pending until
the pinned source contains the fix.

[Verify](../verify-fleet-change/SKILL.md) the affected behavior with the workaround.
In a disposable checkout remove only its module and repeat the probe. If the fixed
pin is unavailable, report what still needs testing. A clean evaluation alone
cannot establish equivalent behavior.

For a [cleanup PR](../../../.github/scripts/upstream-publish.py), check the exact
deletion and CI on the current head. Preserve reviewer edits and leave unexpected
diffs for manual review.
