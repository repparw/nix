---
name: verify-fleet-change
description: Verify proposed NixOS fleet and Home Manager changes against observable effective configuration, generated files, systemd units, and focused tests. Use after editing modules or aspects and before requesting review or deployment.
---

# Verify fleet changes

Verify the behavior the change is meant to produce, not just whether Nix evaluates.
This skill covers the proposed configuration in the checkout. It does not
activate a host or establish running-fleet health.

## Define the claim

Read the changed source and relevant aspect composition. Before choosing a
command, identify:

- **Claim:** the specific behavior expected after the change.
- **Scope:** affected hosts/users, and hosts that should stay unchanged.
- **Observation:** an effective option, generated unit/file, package output,
  or existing test whose value would distinguish success from failure.
- **Boundary:** what that observation cannot prove without a build or runtime check.

Choose the narrowest useful observation. For a shared aspect or default,
cover every affected host, not only the machine running the agent. Discover
hosts from the flake rather than assuming a copied list.

## Execute and compare

Run the selected probe on the actual checkout. Compare the observed value
with the claimed outcome; a successful exit status or a derivation path alone
is not evidence of the intended behavior. Check an unaffected host or
previous value when the change could cause a regression.

For changes not yet committed, verify the working tree locally: CI validates
a committed revision, not uncommitted edits. Once a PR exists,
consult CI for its exact head before repeating expensive checks. Use existing
focused tests in the owning aspect's `perSystem.checks`,
[modules/checks.nix](../../../modules/checks.nix), or nearby test files; do not
duplicate the entire CI matrix. Run one-off verification as ad-hoc `nix eval` /
`nix build` commands; never add a `perSystem.checks` entry just to confirm
option or package wiring. Add a permanent check only for custom scripts,
transforms, or recurring regressions, co-located in the owning aspect and wired
into [ci-impact.mjs](../../../.github/scripts/ci-impact.mjs).

Apply these rules to each probe:

- Pass `--no-update-lock-file` on every `nix eval` and `nix build` probe.
- To inspect a generated Home Manager file, build its individual
  `xdg.configFile.<path>.source` or `home.file.<path>.source`. This avoids
  building `home.activationPackage` or the full system closure.
- `nix build` can reuse cached check outputs. Confirm in the build log that
  the check executed before reporting a fresh run.
- Git-backed flake evaluation includes only Git-tracked Nix files. Check
  that new Nix files are tracked and honor host `max-jobs` and `cores`.

If evaluation fails, inspect the error, source diff, and aspect composition
before changing inputs.

## Report

State the claim, checked revision or working-tree state, affected hosts, exact
commands, observed values, expectation, and pass/fail result. Identify any
skipped hosts or unverified effects. CI's stubbed host evaluation is not a
native system build. Temporary logs are optional for quick evaluations; retain
build failure output when needed, and don't delete unrelated `result` links
or store paths.

Do not deploy, activate, use `--dry-activate`, or mutate remote host state.
For authorized activation and live service verification use
[fleet-operations](../fleet-operations/SKILL.md).
