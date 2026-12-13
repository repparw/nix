---
name: verify-fleet-change
description: Verify proposed NixOS fleet and Home Manager changes against observable effective configuration, generated files, systemd units, and focused tests. Use after editing modules or aspects and before requesting review or deployment.
---

# Verify fleet changes

Verify the proposed configuration in the checkout. These probes cannot
establish the health of running hosts.

## Define the claim

Read the changed source and relevant aspect composition. Identify the expected
behavior, affected hosts and users, and any hosts that should stay unchanged.
Choose the narrowest observation that would distinguish success from failure.
State what still requires a build or a runtime check.

For a shared aspect or default, discover hosts from the flake and cover every
affected host. Include an unaffected host or a previous value for comparison
when the change could cause a regression.

## Execute and compare

Default to an ad hoc `nix eval` or `nix build --no-link` in the checkout.
Pass `--no-update-lock-file` to both commands. Git-backed flakes ignore
untracked `.nix` files, so check that Git tracks new files. Honor the host's
`max-jobs` and `cores` limits.

Compare the observed value with the claim. A zero exit status or a derivation
path alone cannot prove the intended behavior. If evaluation fails, inspect
the error, source diff and aspect composition before changing inputs.

Verify uncommitted edits locally. Once a PR exists, consult CI for its exact
head before repeating expensive checks. Reuse focused tests in the owning
aspect's `perSystem.checks`, [modules/checks.nix](../../../modules/checks.nix)
or nearby test files. Avoid duplicating the CI matrix.

Keep option and package wiring checks ad hoc. Add permanent checks only for
custom scripts, transforms or recurring regressions. Co-locate them in the
owning aspect and wire them into [ci-impact.mjs](../../../.github/scripts/ci-impact.mjs).

## Probe patterns

Replace the angle-bracketed placeholders and run the relevant block from the
repository root.

### Cross-fleet options

Choose a JSON-serializable option available on each host. Compare the values
by host against the expected scope of the change.

```sh
nix eval --no-update-lock-file --json .#nixosConfigurations \
  --apply 'builtins.mapAttrs (_: h: h.config.<option>)'
```

### Rendered systemd units

Keep the full unit name, including its suffix, inside the inner quotes so Nix
treats it as one attribute. Inspect every relevant directive. A single `grep`
match can miss conflicting or missing lines.

```sh
nix eval --no-update-lock-file --raw \
  '.#nixosConfigurations.<host>.config.systemd.units."<unit>".text'
```

### Home Manager files

Some hosts have no Home Manager users. Confirm the user and file key first.
For a `home.file` entry, replace `xdg.configFile` with `home.file` below.
Inspect the individual source to avoid building `home.activationPackage`.

```sh
file=$(nix build --no-update-lock-file --no-link --print-out-paths \
  '.#nixosConfigurations.<host>.config.home-manager.users.<user>.xdg.configFile."<path>".source') &&
  cat "$file"
```

### Built packages and CLIs

Use the package's full flake attribute and a local, read-only invocation that
exercises the change. Run the built binary directly to avoid an older version
on `PATH`. For fleet commands, also consider `.#checks.<system>.fleet-cli`.

```sh
out=$(nix build --no-update-lock-file --no-link --print-out-paths \
  '.#<package-attribute>') &&
  "$out/bin/<program>" <arguments>
```

### Focused checks

```sh
nix build --no-update-lock-file --no-link --print-out-paths -L \
  ".#checks.$(nix config show system).<check>"
```

Confirm in this invocation's build log that the tests ran before reporting a
fresh run. Report cached results separately. Use `--rebuild` only when the
output already exists locally and is deterministic. Nix compares the rebuilt
output with the existing one.

## Report

State the claim, checked revision or working-tree state, affected hosts, exact
commands, expected and observed values, and pass or fail. Identify skipped
hosts and unverified effects. CI's stubbed host evaluation cannot prove a
native system build succeeds.

Logs are optional for quick checks. Retain relevant build failure output.
Leave unrelated `result` links and store paths intact.

Do not deploy, activate, use `--dry-activate`, or mutate remote host state.
For authorized activation and live service verification use
[fleet-operations](../fleet-operations/SKILL.md).
