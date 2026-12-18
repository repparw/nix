# Agent guidance

Source of truth: Nix modules, scripts, and tests. Read the relevant source
before proposing or changing behavior. For Den composition, prefer
`includes` for aspects and `imports` for actual Nix module imports; keep
fleet topology in `modules/entities.nix`, shared behavior in aspects, and
host-specific behavior in host modules.

- Never commit plaintext secrets. Use `sops-nix`.
- All fleet changes go through PR -> merge -> CI-promoted `deploy`; do not
  mutate live host state unless explicitly requested.
- Use `nh search` for nixpkgs and Home Assistant packages, options, issues, and PRs.
- Check upstream issues before adding a local workaround. For merged fixes,
  verify the exact pinned `flake.lock` revision.

## Documentation policy

**Code and tests describe how the system works.** Do not duplicate host
inventories, service settings, deployment stages, timers, or source-file maps
in Markdown. Routine implementation changes do not require docs edits.

- Put constraints in Nix types, assertions, CI checks, or a brief inline comment
  next to the code they protect — not in separate Markdown prose.
- Put decisions and reasoning in commit messages and PRs so `git blame` finds
  them.
- Reserve Markdown runbooks for disaster recovery when the normal system is
  unavailable. Keep them narrow, link to source instead of copying it, and
  update them only when the operator recovery procedure changes.
- Keep historical research notes in the Obsidian vault. They are snapshots, not
  live configuration references.

Find relevant documentation by task and filename; there is no mandatory
documentation index to synchronize. A missing doc page does not imply that
the feature is absent.

## Work tracking

GitHub Issues are the work tracker. Use native sub-issues and dependencies;
check existing labels and issue comments before modifying a ticket. A PR is
not itself a triage request.
