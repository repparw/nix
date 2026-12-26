# Agent guidance

Source of truth: Nix modules, scripts, and tests. Read the relevant source
before proposing or changing behavior. For Den composition, prefer
`includes` for aspects and `imports` for actual Nix module imports; keep
fleet topology in `modules/entities.nix`, shared behavior in aspects, and
host-specific behavior in host modules.

- Never commit plaintext secrets. Use `sops-nix`.
- In the dev shell, run linters directly and use `treefmt <paths>` for targeted
  formatting. Use `nix fmt -- <paths>` if the shell is missing or its formatter
  inputs have changed since shell entry.
- Use `nh search` for nixpkgs and Home Assistant packages, options, issues, and PRs.
- Check upstream issues before adding a local workaround. For merged fixes,
  verify the exact pinned `flake.lock` revision.

## Documentation policy

**Code and tests describe how the system works.** Do not duplicate host
inventories, service settings, deployment stages, timers, or source-file maps
in Markdown. Routine implementation changes do not require docs edits.

Write Markdown for decisions and non-obvious reasons, constraints that an agent
could otherwise violate, and recovery procedures that must work when the
normal system is unavailable. Update those pages only when the _decision,
safety boundary, or operator procedure_ changes. Keep commands next to
the procedure they are needed for, and link to source instead of copying it.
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
