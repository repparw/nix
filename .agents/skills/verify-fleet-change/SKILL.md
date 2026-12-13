---
name: verify-fleet-change
description: Verify proposed NixOS fleet and Home Manager changes with the Nix CLI. Use after editing modules or aspects and before review or deployment to check effective options, generated files and units, package behavior, or focused tests.
---

# Verify fleet changes

Work on the proposed configuration in this checkout. Do not deploy, activate,
use `--dry-activate`, or change remote hosts. For authorized activation and live
service checks, use [fleet-operations](../fleet-operations/SKILL.md).

## Launch

Start Bash at the repository root. Use the installed Nix CLI with flakes enabled,
Git, jq, and util-linux `script`. Nix needs store access and may fetch locked
inputs or build dependencies. No host login or running service is required.

Run this block once per session. Each `fleet_probe` starts a fresh Bash in its
own PTY and exits with the command's status. Keep this shell for the recipes
and cleanup. Separate runs can share the Nix store. Keep the checkout stable
while comparing results.

```bash
proof=$(mktemp -d /tmp/verify-fleet-change.XXXXXXXX)
printf 'Evidence in %s\n' "$proof"
fleet_state() {
  git rev-parse HEAD
  git status --short --untracked-files=all
  sha256sum flake.lock
  if test -L result; then readlink result; fi
}
fleet_state | tee "$proof/before"
nix --version
fleet_probe() {
  local log body
  log=$(mktemp "$proof/$1.XXXXXXXX") || return
  body=$(cat) || return
  printf 'Transcript in %s\n' "$log"
  SHELL="$(command -v bash)" script -qefc "set -euxo pipefail
    git rev-parse HEAD
    nix eval --no-update-lock-file --json .#nixosConfigurations --apply builtins.attrNames | jq -ce 'select(length > 0)'
    $body" "$log" </dev/null
}
```

## Doctor

```bash
fleet_probe doctor </dev/null
```

Require exit zero, the intended revision and a nonempty host list consistent
with [the fleet definition](../../../modules/entities.nix). Confirm new Nix
files are tracked. The Git flake omits untracked files. Every probe repeats
this read-only check before its commands. After a failure, inspect the error,
diff and aspect composition, then rerun Doctor before retrying.

## Drive

Read the change and its Den composition. State the expected behavior, affected
hosts and users, and what would disprove it. Choose the narrowest observation
in the [feature map](features/README.md). Adapt the selector and expected
result to the change. For a shared aspect, check every affected host. Compare
an unaffected host or the previous value when a regression is possible.

Use `--no-update-lock-file` for every `nix eval` and `nix build`. Build with
`--no-link` and keep the host's `max-jobs` and `cores` limits. Verify uncommitted
changes locally. For a PR, check CI at its exact head before repeating expensive
work. CI's stubbed evaluation cannot establish that a native build succeeds.
Use one-off probes for option or package wiring. Before adding a permanent
check, follow the [test selection rules](features/focused-checks.md#gotchas).

## Evidence

Each transcript in `$proof` records the action, combined output and exit code.
Use only nonsecret arguments and outputs because Bash traces expanded commands.
Record the claim, revision and working-tree state, hosts, expected and actual
values, verdict and transcript paths. Include the exact commands and any
skipped targets or effects that still need a build or runtime check.

Inspect the generated content or run the built program's local entry point.
A store path or zero exit alone cannot establish behavior. Use existing test
fixtures only at the boundary they isolate and report what they replace.

## Cleanup

Each probe closes its PTY on exit, including failures. After the last probe,
compare the checkout, lock file and existing result link with the baseline.
Investigate differences without undoing someone else's work. Leave store paths
and evidence intact.

```bash
fleet_state >"$proof/after"
diff -u "$proof/before" "$proof/after"
unset -f fleet_probe fleet_state
grep -H 'COMMAND_EXIT_CODE=' "$proof"/*.*
```
