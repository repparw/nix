# Host options

Find which machines would accept a reboot after an automatic upgrade.

## Sub-features

- `upgrade-policy` compares upgrade eligibility and reboot permission by host.

## How to get to it (user POV)

Query `system.autoUpgrade` through the checkout's `nixosConfigurations` output.

## Driving it with Nix

Preconditions: Read the [upgrade policy](../../../../modules/aspects/auto-upgrade.nix)
and identify which hosts include the server aspect.

- **Compare roles.** Expect one row per host from Doctor. Upgrades should be
  enabled across the fleet. Only hosts with the server override should allow
  reboots. Compare each pair of booleans with the host's role.

```bash
fleet_probe upgrade-policy <<'SH'
nix eval --no-update-lock-file --json .#nixosConfigurations \
  --apply 'builtins.mapAttrs (_: h: { inherit (h.config.system.autoUpgrade) enable allowReboot; })' |
  jq -e .
SH
```

## Gotchas

Permission to reboot does not establish whether an upgrade will require one
or when it will happen.
