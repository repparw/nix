---
type: Runbook
title: Update Rollback
description: Recover a fleet node after a failed auto-upgrade activation or manual switch.
when: Read when a node misbehaves after activation or automatic rollback needs inspection.
resource: modules/aspects/auto-upgrade.nix
tags: [runbook, recovery, updates, pi, alpha, epsilon, auto-upgrade]
---

# Update Rollback

Each host's `nixos-upgrade.timer` requires successful CI for the exact current
`main` SHA and pins that revision before running `nixos-rebuild build`. See
[fleet operations](fleet-operations.md).

## Automatic rollback

`system.autoUpgrade.rollback` activates live switches with `test` behind a
transient 60s rollback guard and verifies `sshd` and `tailscaled` before
committing to the system profile and bootloader. Rollback may still fail if a
broken activation prevents recovery. Inspect the journal and affected host:

```sh
journalctl -u nixos-upgrade -b --no-pager
fleet debug alpha
```

## Manual rollback

For a regression discovered after activation (or after a manual
switch), select a known-good generation on the affected node. Get explicit
authorization before switching generations.

```sh
(
  nix-env --list-generations --profile /nix/var/nix/profiles/system || exit 1
  printf 'Known-good generation number: ' >&2
  IFS= read -r generation || exit 1
  printf '%s' "$generation" | grep -Eq '^[0-9]+$' || exit 1
  test -L "/nix/var/nix/profiles/system-${generation}-link" || exit 1
  sudo "/nix/var/nix/profiles/system-${generation}-link/bin/switch-to-configuration" switch
)
```

A reboot-old-entry works too: alpha and epsilon use EFI loaders; pi uses
extlinux via the Pi firmware.

## Check database compatibility before rollback

If Jellyfin answers `/health` but library requests return HTTP 500 after a
version downgrade, check its logs for a database schema mismatch. When the
database has already migrated, deploy a Jellyfin version compatible with that
schema.

## After a rollback

1. Inspect the service journal and retained job records in
   `/var/lib/fleet-unit-state/`.
2. Fix or explicitly revert the bad configuration through a PR. Once its
   exact-SHA CI passes on `main`, each host's next `nixos-upgrade.timer` run
   will pull it.
3. To trigger an authorized retry on a host immediately, start
   `nixos-upgrade.service` on that host after verifying the change with the
   [verification skill](../../.agents/skills/verify-fleet-change/SKILL.md):

   ```sh
   ssh root@alpha 'systemctl start nixos-upgrade.service'
   ```

## Related

- [Fleet operations](fleet-operations.md)
