# Systemd units

Inspect what systemd would execute for the root filesystem health check.

## Sub-features

- `health-unit` checks the rendered service command and state directory.

## How to get to it (user POV)

Read `btrfs-health-root.service` in the proposed systemd units for `alpha`.

## Driving it with Nix

Preconditions: The host includes the [maintenance aspect](../../../../modules/aspects/btrfs-maintenance.nix).

- **Inspect the service.** Require a oneshot unit, a state directory named
  after the service and an `ExecStart` that points to the generated
  `btrfs-health-root-start` program. Check all three lines.

```bash
fleet_probe health-unit <<'SH'
nix eval --no-update-lock-file --raw \
  '.#nixosConfigurations.alpha.config.systemd.units."btrfs-health-root.service".text' |
  grep -E '^(Type|StateDirectory|ExecStart)='
SH
```

## Gotchas

Quote the dotted unit name inside the attribute path. A single matching line
makes `grep` succeed. Inspect the complete selection. Never run the start
program against a live filesystem. Use the [fixture check](focused-checks.md)
for its behavior.
