# Agent guidance

Read the relevant modules, scripts and tests first. Prefer native options and
tools when they cover the behavior. Put settings such as firewall exceptions
in the service or aspect that needs them. Keep host-specific choices in host
modules and fleet topology in `modules/entities.nix`.

- Use Den `includes` for aspects and `imports` for Nix modules.
- Never commit plaintext secrets. Use `sops-nix`.
- Use `nh search` for Nixpkgs packages, issues and PRs, and for NixOS and
  Home Manager options.
- Before adding a workaround, check upstream issues and
  [verify the locked revision](.agents/skills/watch-upstream/SKILL.md).

## Documentation

Update Markdown when a decision, safety boundary or operator procedure changes.
Keep each procedure with its commands. Link to source for configuration and
inventories. Find docs by task and filename. Keep historical research in the
Obsidian vault.

## Work tracking

Open requested PRs ready for review by default. Use a
[Conventional Commits title](.github/workflows/pr-title.yml) and report
verification results and gaps.

Track work in GitHub Issues with native sub-issues and dependencies. Check
labels and comments before editing a ticket. A PR alone does not request triage.
