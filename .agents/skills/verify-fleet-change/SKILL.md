---
name: verify-fleet-change
description: "Verify proposed NixOS and Home Manager changes before review or deployment using effective options, generated artifacts and focused checks."
---

# Verify a proposed fleet change

Work in the checkout. Leave activation, including dry activation, and remote state to
[fleet-operations](../fleet-operations/SKILL.md). A successful evaluation alone
cannot establish runtime health.

## Select a probe

Trace the changed module through its Den aspect and host or user selection. Identify
the observable value or behavior that should change. For shared behavior, derive the
affected hosts from the flake and check each one. Compare with the previous value or
an unaffected host when that could reveal unintended changes.

Use the smallest probe that could disprove the claim. Substitute the actual
attributes in the examples below. Run from the repository root with the existing lock
and build limits. Check that new source files are visible to the Git-backed flake.

- For option wiring, compare effective values across hosts. Account for hosts without
  Home Manager users.

```sh
nix eval --no-update-lock-file --json .#nixosConfigurations \
  --apply 'builtins.mapAttrs (_: h: h.config.<option>)'
```

- For a unit, inspect the generated command, dependencies and relevant environment.
  Keep the unit suffix.

```sh
nix eval --no-update-lock-file --raw \
  '.#nixosConfigurations.<host>.config.systemd.units."<unit>".text'
```

- For a Home Manager file, confirm the actual user and key. Build the individual
  source and inspect the rendered value or symlink target in `$out`. Keep private
  values out of output.

```sh
out=$(nix build --no-update-lock-file --no-link --print-out-paths \
  '.#nixosConfigurations.<host>.config.home-manager.users.<user>.xdg.configFile."<path>".source')
```

- For packages, run the built executable by its store path to avoid testing an older
  installation. For custom behavior, find the owning aspect's checks or
  [shared checks](../../../modules/checks.nix).

```sh
nix build --no-update-lock-file --no-link --print-out-paths -L \
  ".#checks.$(nix config show system).<check>"
```

## Interpret results

Inspect the actual value, artifact or assertion. A store path only identifies the
result. Separate cached results from fresh runs, and stub evaluation from a native
build. Check CI for the current PR revision before repeating expensive work.

Keep simple wiring probes local. For a recurring failure in custom logic, add a
focused regression check where the behavior lives and include it in
[CI impact selection](../../../.github/scripts/ci-impact.mjs).

Report the revision or working changes, affected hosts, command, expected and
observed behavior, failures and any live checks still needed. Preserve unrelated
result links and store paths.
