# Agent guidance

Source of truth: Nix modules, scripts, and tests. Read the relevant source
before proposing or changing behavior. For Den composition, prefer
`includes` for aspects and `imports` for actual Nix module imports; keep
fleet topology in `modules/entities.nix`, shared behavior in aspects, and
host-specific behavior in host modules.

- For Nix edits, use [verify-fleet-change](.agents/skills/verify-fleet-change/SKILL.md).
  Include new files before evaluating. If Git is read-only, use the skill's
  `with-sources.sh` helper.
- Declare inputs with `flake-file.inputs` in the owning module. Regenerate
  `flake.nix` with `nix run .#write-flake`.
- Host PATHs differ. Check `command -v` for optional tools such as `python3` and
  `jq` before using them. Run missing commands through `,` or `nix shell`.
- Never commit plaintext secrets. Use `sops-nix`.
- Use `nh search` for nixpkgs and Home Assistant packages, options, issues, and PRs.
- Check upstream issues before adding a local workaround. For temporary fixes,
  use [watch-upstream](.agents/skills/watch-upstream/SKILL.md). Verify merged fixes
  against the exact revision in `flake.lock`.

## Documentation policy

**Code and tests describe how the system works.** Do not duplicate host
inventories, service settings, deployment stages, timers, or source-file maps
in Markdown. Keep routine changes in code and one-time rollout steps in the handoff.

Write Markdown for decisions and non-obvious reasons, constraints that an agent
could otherwise violate, and recovery procedures that must work when the
normal system is unavailable. Update those pages only when the _decision,
safety boundary, or operator procedure_ changes. Keep commands next to
the procedure they are needed for. Link to the owning source in the body
instead of copying it.
Keep historical research notes in the Obsidian vault. They are snapshots, not
live configuration references.

Keep task-specific pages narrow. Link to details in other files rather than
combining unrelated procedures. Read those details only when the task needs them.

Find relevant documentation by task and filename; there is no mandatory
documentation index to synchronize. A missing doc page does not imply that
the feature is absent.

## Work tracking

GitHub Issues are the work tracker. Use native sub-issues and dependencies;
check existing labels and issue comments before modifying a ticket. A PR is
not itself a triage request.
