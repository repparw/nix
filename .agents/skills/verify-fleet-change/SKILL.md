---
name: verify-fleet-change
description: "Verify proposed NixOS and Home Manager changes before review or deployment using effective options, generated artifacts and focused checks."
---

# Verify a fleet change

In the dev shell, run linters directly and format with `treefmt <paths>`.
Outside the shell or after formatter inputs change, use `nix fmt -- <paths>`.

Work in the checkout. Leave activation (including dry activation) and live checks
to [fleet-operations](../fleet-operations/SKILL.md).

Trace the changed aspect to its hosts and users. For shared changes, check every
affected host in `nixosConfigurations`. Compare with the previous value or an
unaffected host to catch unintended changes.

Use `nix eval --no-update-lock-file` or `nix build --no-update-lock-file --no-link`.
Respect configured build limits. Run `git add -N -- <file>` before evaluating
new sources. If the index is read-only, evaluate `path:<dir>#<target>` from a
temporary copy of tracked working files plus only the new sources you name.
Nix ignores `GIT_INDEX_FILE` for Git flakes.

Group related values from one host and revision in a single evaluation so they
share the module graph. This query returns two settings together.

```sh
nix eval --no-update-lock-file --json .#nixosConfigurations.alpha.config \
  --apply 'c: { inherit (c.networking) hostName; inherit (c.system) stateVersion; }'
```

Pass related check targets to one `nix build`. On memory-constrained machines,
evaluate heavy hosts one at a time so each process releases its heap. Before a
large or cross-architecture build, inspect cache misses with `--dry-run`, then
confirm a compatible builder is available for the remaining work.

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
