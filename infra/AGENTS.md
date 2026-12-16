# OpenTofu changes

Choose the root before running OpenTofu. [OCI](README.md),
[Cloudflare](cloudflare/README.md) and the [router](router/README.md) have
independent state. Read the selected root's procedure.

Use a worktree for offline validation. Before a live plan, verify the checkout,
state and private inputs in the corresponding root under `~/Projects/nix/infra`
on Alpha. If state or inventory is missing, stop and investigate before importing
or regenerating anything. Keep state, credentials, inventory and plans private.

Review the full plan. Apply, import and state repair each require authorization
for that operation. Apply only the reviewed plan. After a state change, follow
[Alpha's backup procedure](../docs/runbooks/host-recovery.md#restore-the-opentofu-state)
and report the backup result separately.
