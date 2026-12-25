# OCI infrastructure

Use the [live state on Alpha](AGENTS.md) with the intended OCI CLI profile
and private `terraform.tfvars` containing `compartment_id`. Keep plans, state
and inputs private. Worktree copies cannot establish production drift.

## Review replacements

Stop on any unexpected destruction or replacement. Epsilon's Always Free A1
capacity may be impossible to reacquire. Its boot volume holds the NixOS
installation. A service backup cannot recreate it. Preserve the reserved
public IP even if the instance needs rebuilding.

- Keep the original launch image IDs in [compute.tf](compute.tf). The hosts
  were converted to NixOS in place. Tracking newer images would replace them.
- Check Epsilon's boot volume in OCI under the instance's attached volumes.
  Managing it independently [can force replacement](https://github.com/oracle/terraform-provider-oci/issues/2422)
  because OCI omits the launch source on read.
- Assign IPv6 on the existing VNIC. Changing the instance's IPv6 creation
  flag would replace Epsilon.

Review the full plan even with `prevent_destroy`. Removing the declaration
also removes the guard. Apply only the approved plan and verify a clean
follow-up plan.

## Mu exit node

Keep [Mu’s forwarding filter](../modules/hosts/mu.nix) when changing Tailscale
routing. Tailscale accepts forwarded traffic from the tailnet. The separate
filter prevents exit clients from reaching private networks and OCI instance
metadata through Mu.

## Recovering state

If `~/Projects/nix/infra/terraform.tfstate` is missing or suspect, stop.
[Restore and verify Alpha's archived state](../docs/runbooks/host-recovery.md#restore-the-opentofu-state)
first. Keep a private copy of any existing state before an authorized repair.

Only consider import if no usable backup exists. Verify the tenancy and
[import mappings](imports.tf) against the live resources. Check the primary
VNIC's IPv6 addresses separately for the OCID of `oci_core_ipv6.epsilon`.
Obtain approval before importing. Investigate any remaining plan changes
before adopting drift, then [back up the repaired state](../docs/runbooks/host-recovery.md#restore-the-opentofu-state).
