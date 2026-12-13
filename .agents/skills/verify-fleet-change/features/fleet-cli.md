# Fleet CLI

Check that users and scripts see the same command usage in the proposed fleet package.

## Sub-features

- `fleet-registry` lists machine-readable commands.
- `fleet-help` checks the help shown for a registered command.

## How to get to it (user POV)

Run `fleet commands --json` and `fleet backup status --help` from the built package.

## Driving it with Nix

Preconditions: Build and run the `alpha` package on x86_64 Linux. Use the
[command definitions](../../../../modules/aspects/cli/fleet.nix) for expected usage.

- **Look up the command.** Require a registry entry with path `["backup","status"]`.
- **Compare help.** The usage line must match the registry entry exactly.

```bash
fleet_probe fleet-help <<'SH'
out=$(nix build --no-update-lock-file --no-link --print-out-paths \
  .#nixosConfigurations.alpha.config.modules.fleet-cli.package)
usage=$("$out/bin/fleet" commands --json |
  jq -er '.[] | select(.path == ["backup","status"]) | .usage')
"$out/bin/fleet" backup status --help | grep -Fx "Usage: $usage"
SH
```

## Gotchas

The `fleet` on `PATH` may be an older build. Keep `--help` on the status command.
Omitting it queries fleet machines. Discovery and help cannot prove backup health.
