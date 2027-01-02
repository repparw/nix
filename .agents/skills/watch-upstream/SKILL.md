---
name: watch-upstream
description: "Add, audit or retire temporary workarounds for fixes missing from pinned Nix flake inputs."
---

# Maintain upstream workarounds

Check the exact locked input. For packaged fixes, inspect the source selected
by the pinned package. A merged PR or an inactive fallback alone cannot
establish that the fix shipped.

Keep each workaround in one [upstream module](../../../modules/aspects/upstream/)
with its rationale and upstream reference. Keep permanent behavior and
regression checks in the owning aspect. For a containerized service, inspect
and override the unit inside the container.

Let Nix select the fallback when possible. Check packages on `prev`, probe
upstream options without the backport, or compare against the first release
known to contain the fix. Recheck version-specific patches when the pin moves.

[Verify](../verify-fleet-change/SKILL.md) the affected behavior with the workaround.
For runtime fixes, exercise the failing operation.

For cleanup, repeat the probe in a disposable checkout of current main with
only the candidate module removed. Preserve reviewer edits and limit cleanup
PRs to verified deletions. Report missing evidence for any modules you keep.
