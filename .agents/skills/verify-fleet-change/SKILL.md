---
name: verify-fleet-change
description: "Verify proposed NixOS and Home Manager changes before review or deployment using effective options, generated artifacts and focused checks."
---

# Verify a fleet change

In the dev shell, run linters directly and format with `treefmt <paths>`.
Outside the shell or after formatter inputs change, use `nix fmt -- <paths>`.

Work in the checkout. Leave activation (including dry activation) and live checks
to [fleet-operations](../fleet-operations/SKILL.md).

Trace the change to affected hosts and users in `nixosConfigurations`. Check
each against its previous value or an unaffected host. Check CI on the exact
PR head before repeating expensive work.

Use `nix eval --no-update-lock-file` or `nix build --no-update-lock-file --no-link`.
Respect configured build limits. Run `git add -N -- <file>` before evaluating
new sources. If the index is read-only, evaluate `path:<dir>#<target>` from a
temporary copy of tracked working files plus only the new sources you name.
Nix ignores `GIT_INDEX_FILE` for Git flakes.

Group related values in one evaluation per host and revision. Batch related
build targets. On memory-constrained machines, evaluate heavy hosts one at a
time. For large or cross-architecture builds, use `--dry-run` to check cache
misses and confirm a compatible builder can handle the rest.

- For wiring, inspect the effective option, rendered unit or individual Home Manager
  file. Some hosts have no Home Manager users. Record one-off probes in the PR.
- For a CLI, run the binary from the store path printed by `--print-out-paths`
  to avoid testing an older installation.
- For custom logic, run the owning aspect's checks or [shared checks](../../../modules/checks.nix).
  Extend them for regressions they miss. Exercise the failing behavior and
  a working case.

[Full CI](../../../.github/scripts/run-checks.sh) discovers `checks.x86_64-linux`
automatically. Check [path selection](../../../.github/scripts/ci-impact.mjs)
for narrower runs and [native builds](../../../.github/scripts/extra-builds.mjs)
for other architectures. Distinguish cached results and stubbed evaluations
from native builds and runtime checks.
