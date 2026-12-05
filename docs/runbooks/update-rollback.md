---
type: Runbook
title: Update Rollback
description: Recover a fleet node after a failed deploy-rs activation or manual switch.
when: Read when a node misbehaves after activation or native rollback needs inspection.
resource: modules/deploy.nix
tags: [runbook, recovery, updates, pi, alpha, epsilon, deploy-rs]
---

# Update Rollback

Pi's 05:30 timer requires successful CI for the exact current main SHA.
deploy-rs builds selected hosts concurrently and activates them sequentially,
with no custom host ordering or application-health soak. See
[fleet operations](fleet-operations.md).

## Automatic rollback

deploy-rs attempts to roll back failed or unconfirmed activations. This
is not a distributed atomic transaction; rollback may itself fail. The
controller does not maintain additional rollback roots or perform a second
round of activation. Inspect the journal and affected host:

```sh
journalctl -u fleet-deploy-run -b --no-pager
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
2. Fix or explicitly revert the bad configuration through a PR. The next
   new main commit is eligible after its exact-SHA CI passes; the same
   failed SHA is skipped by the automatic timer.
3. To retry the unchanged SHA explicitly, run `fleet-update deploy --force`
   on Pi. For a single host, use `fleet-update deploy alpha`.
   Use the [verification skill](../../.agents/skills/verify-fleet-change/SKILL.md)
   to check the affected behavior before an authorized retry.

   ```sh
   ssh root@pi 'fleet-update deploy alpha'
   ```

## Related

- [Fleet operations](fleet-operations.md)
