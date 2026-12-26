---
name: watch-upstream
description: "Add, audit or retire temporary workarounds for fixes missing from pinned Nix flake inputs."
---

# Maintain upstream workarounds

Check the exact locked input. For nixpkgs, look up the PR with `nh search prs`.
For packaged fixes, inspect the source selected by the pinned package.
A merged PR or an inactive fallback alone cannot establish that the fix shipped.

Keep each workaround in one [upstream module](../../../modules/aspects/upstream/)
with its rationale and upstream reference. Extend the owning Den aspect from
that module. For a containerized service, inspect the unit inside the container
and apply the override there. Keep permanent behavior and regression checks
in the owning aspect.

Let Nix select the fallback when possible. Check packages on `prev`, probe
upstream options without the backport, or compare against the first release
known to contain the fix. Recheck version-specific patches when the pin moves.

[Verify](../verify-fleet-change/SKILL.md) the affected behavior with the workaround.
In a disposable checkout, remove only that module and repeat the probe.
A successful build alone cannot prove a runtime fix.

For a cleanup audit, start from current main and check each module independently.
Keep uncertain cases and report the missing evidence. Limit cleanup PRs to
verified deletions, preserve reviewer edits and check CI on the current head.
