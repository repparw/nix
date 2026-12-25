---
name: verify-fleet-change
description: "Verify proposed NixOS and Home Manager changes before review or deployment using effective options, generated artifacts and focused checks."
---

# Verify a fleet change

Work in the checkout. Leave activation (including dry activation) and live checks
to [fleet-operations](../fleet-operations/SKILL.md).

Trace the changed aspect to its hosts and users. For shared changes, check every
affected host in `nixosConfigurations`. Compare with the previous value or an
unaffected host to catch unintended changes.

Before evaluating a new file, run `git add -N -- <file>`. If the index is
read-only, use [with-sources.sh](scripts/with-sources.sh) from the repository
root. It copies tracked working files and only the new files you name.
Nix ignores a temporary `GIT_INDEX_FILE`.

```sh
bash .agents/skills/verify-fleet-change/scripts/with-sources.sh modules/example.nix -- eval .#nixosConfigurations.alpha.config.networking.hostName
```

Use `nix eval --no-update-lock-file` or `nix build --no-update-lock-file --no-link`.
Parse changed modules with `nix-instantiate --parse <file>` if evaluations are
stubbed. Respect configured build limits.
For a foreign architecture, inspect `nix build --dry-run` and confirm a compatible
builder before attempting a build.

- For wiring, inspect the effective option, rendered unit or individual Home Manager
  file. Some hosts have no Home Manager users.
- For a CLI, run the binary from the store path printed by `--print-out-paths`
  to avoid testing an older installation.
- For custom logic, use the owning aspect's checks or [shared checks](../../../modules/checks.nix).
  Keep wiring probes ad hoc. Add regression checks for recurring failures and
  include them in [CI selection](../../../.github/scripts/ci-impact.mjs).

Check CI for the exact PR head before repeating expensive work. Report expected
and observed behavior, cached results and coverage gaps. A stubbed evaluation
cannot establish native build success or runtime health.
