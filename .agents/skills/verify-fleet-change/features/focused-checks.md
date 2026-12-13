# Focused checks

Test how the proposed root filesystem health script responds to storage
pressure and malformed readings.

## Sub-features

- `btrfs-check` runs the existing ShellCheck and Node tests in a Nix build.

## How to get to it (user POV)

Select `btrfs-health` from the flake's checks for the local system.

## Driving it with Nix

Preconditions: The local system must expose the [check](../../../../modules/checks.nix)
and have a compatible builder.

- **Build the check.** Require exit zero. For a fresh run, look for the build
  and passing [test cases](../../../../modules/_tests/btrfs-health.mjs) in the
  transcript, including the failure on sustained reserve use and recovery.
  If Nix reused an output, report a cached result. When fresh execution
  matters, repeat the block with `--rebuild` after `nix build` once the
  output exists locally.

```bash
fleet_probe btrfs-check <<'SH'
system=$(nix config show system)
nix build --no-update-lock-file --no-link --print-out-paths -L \
  ".#checks.$system.btrfs-health"
SH
```

## Gotchas

The tests supply a fixture `btrfs` command and temporary state. They exercise
the evaluated script without measuring disk health. A historical build log
cannot prove a fresh run.

Look for existing tests in the owning aspect's `perSystem.checks`,
`modules/checks.nix` or nearby test files. Reserve permanent checks for custom
scripts, transforms or recurring regressions. Keep them in the owning aspect
and account for them in
[CI selection](../../../../.github/scripts/ci-impact.mjs).
