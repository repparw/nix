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

Set `input` and `repo`. For a PR against the input, add `pr`. For a fix in a
package shipped by nixpkgs, add `package` and the upstream `commit`. Add
`build.runner` and `build.attr` when cleanup needs a native build. Extend the
[detector](../../../.github/scripts/upstream-readiness.py) only for a new kind
of evidence.

[Verify](../verify-fleet-change/SKILL.md) the affected behavior with the workaround.
In a disposable checkout remove only its module and repeat the probe. If the fixed
pin is unavailable, report what still needs testing. A clean evaluation alone
cannot establish equivalent behavior.

For a [cleanup PR](../../../.github/scripts/upstream-publish.py), check the exact
deletion and CI on the current head. Preserve reviewer edits and leave unexpected
diffs for manual review.
