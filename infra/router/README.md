# Router infrastructure (OpenTofu)

Use the [authoritative state](../AGENTS.md) and a trusted wired connection.
Even a read can evict the only admin session. Coordinate access first.
If authentication fails, stop. Repeated attempts can lock out the operator,
especially after a firmware change. Check [provider compatibility](https://github.com/repparw/terraform-provider-tplink/blob/main/PROTOCOL.md)
before retrying.

## What is managed

| Resource                 | Address                           | Identity (import ID) |
| ------------------------ | --------------------------------- | -------------------- |
| Static DHCP reservations | `tplink_dhcp_reservation.entries` | MAC address          |
| Port-forwarding rules    | `tplink_port_forward.rules`       | rule name            |

[Inventory reads](inventory.tf) can include private network details in plans
and state. By default only the two resource types above are managed.

Both managed resources carry `lifecycle { prevent_destroy = true }`.
This blocks planned destruction while their resource blocks remain configured.
Removing an entire resource block also removes this protection, so inspect
every plan before approval.

## Adopting network settings

Set `manage_network = true` in the private inventory to plan adoption of
[DHCP and Wi-Fi settings](network.tf). Provision network names and passwords
on the router first. Review the [import plan](#read-only-validation-and-future-imports)
over Ethernet. Expect nine imports and zero writes. Stop on any difference,
since a radio or security change can disconnect clients.

Keep the flag when regenerating inventory. Removing it after adoption plans
to forget those settings without changing the router.

## Inventory

`inventory.auto.tfvars` and `imports.tf` are **generated** from the live
router by the provider's Python inventory tool and are gitignored — they
contain the LAN device inventory (MACs, hostnames). Only the `.example`
files are committed.

Preserve state and inventory on provider changes. Missing files require
[recovery](#state) before any adoption. For an approved reconciliation,
use the provider checkout from [Setup](#setup) and supply `TPLINK_PASSWORD`
privately. Even a dry run authenticates. Compare generated files in a private
directory and copy only reviewed changes. Stop on login errors.

```sh
umask 077
if stage="$(mktemp -d)" && python -m tplink_py.inventory --dir "$stage"; then
  diff -u ~/Projects/nix/infra/router/inventory.auto.tfvars "$stage/inventory.auto.tfvars"
  diff -u ~/Projects/nix/infra/router/imports.tf "$stage/imports.tf"
fi
# Inspect every change; copy approved files manually, then remove the stage.
```

## Setup

The provider is pinned to release `0.2.1` from the
[OpenTofu registry](https://search.opentofu.org/provider/repparw/tplink/latest).
Run `tofu init` to download it and verify its signed checksums using the
committed `.terraform.lock.hcl`. No local plugin build is needed.

The release supports Linux amd64 and arm64, macOS arm64, and Windows amd64. On NixOS the frozen Linux executable needs
`programs.nix-ld.enable = true`.

Remove development overrides and check the selected provider against the
committed lockfile. Supply `TF_VAR_router_password` from a private source.
The AX23 v2 regenerates both pre-authentication keys after reboot, so a key
pin cannot establish a persistent device identity.

Only inventory generation requires a source checkout and Python environment:

```sh
git clone https://github.com/repparw/terraform-provider-tplink
cd terraform-provider-tplink
git checkout v0.2.1
python -m venv .venv
. .venv/bin/activate
pip install ./python
```

## Read-only validation and future imports

Before validating a provider change, [back up the private files](#state).
Require a clean plan. Start with a single firmware read and stop on error
before allowing the full graph to authenticate.

```sh
cd ~/Projects/nix/infra/router &&
  tofu init -lockfile=readonly &&
  tofu plan -input=false -target=data.tplink_firmware.current &&
  tofu plan -detailed-exitcode
```

Exit 1 indicates an error and 2 indicates proposed changes. Investigate
either before proceeding. For a separately approved import, review the saved
plan privately. It can contain the router password.

```sh
cd ~/Projects/nix/infra/router &&
  tofu plan -out=import-review.tfplan &&
  tofu show import-review.tfplan &&
  tofu show -json import-review.tfplan | jq -e '
  any(.resource_changes[]?; .change.importing != null) and
  all(.resource_changes[]?;
    .mode != "managed" or
    (.change.actions == ["no-op"] and .previous_address == null)
  )
'
# STOP unless only the intended imports appear, with no managed resource writes.
# Only after separate approval to update the local state:
# tofu apply import-review.tfplan
```

Verify each import identity manually. The check rules out managed writes
and moves but cannot tell whether the intended devices were selected.

## Destructive-operation audit

Review changes to [device mappings](router.tf) and [network settings](network.tf) separately.

- **Cannot normally** delete an existing reservation or port forward
  while its `prevent_destroy` resource block remains configured.
  Removing the entire block removes that safeguard; inspect the plan.
- **Can** evict an interactive web-UI session when logging in (the router
  allows exactly one admin login).
  Stop on the first login error, including during read-only operations.

Changing a reservation MAC or a forward name can delete the old mapping
before its replacement succeeds. For an intentional removal, first confirm
that the plan fails with `prevent_destroy`. Only with approval for those
specific rows, temporarily lift the guard in [router.tf](router.tf).
Save the plan with `tofu plan -out=reviewed.tfplan` and inspect every action
with `tofu show reviewed.tfplan`. Get separate approval to apply that exact
plan with `tofu apply reviewed.tfplan`. Restore the guard immediately.

## State

After an apply, import, or inventory edit, follow the
[Alpha state backup procedure](../../docs/runbooks/host-recovery.md#restore-the-opentofu-state).
Check the Restic archive for `infra/router/terraform.tfstate` and, when present,
`infra/router/inventory.auto.tfvars`. The inventory can contain unapplied edits
that neither Git nor the router can recover.
Only regenerate inventory if recovery fails. Compare it with the last trusted
copy before accepting changes made outside OpenTofu.

## Reservation device names are client-controlled

For connected clients, the router reads back the DHCP hostname. A custom
label can produce an inconsistent result even after the MAC-to-IP mapping
was written. Inspect the mapping and state before retrying. Change the
hostname on the client, reconnect and check the next plan.
