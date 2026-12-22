# OpenTofu

[OCI](README.md), [Cloudflare](cloudflare/README.md) and the [router](router/README.md)
have independent state. Read the selected root's procedure before planning.

Use worktrees for offline validation. For live plans, verify the checkout, state
and private inputs under `~/Projects/nix/infra` on Alpha. Investigate missing state
or inventory before importing or regenerating anything. Keep plans and state private.

Apply only the reviewed plan. Apply, import and state repair each require authorization.
After a state change, run and verify [Alpha's backup](../docs/runbooks/host-recovery.md#restore-the-opentofu-state)
separately.
