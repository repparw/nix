---
type: Runbook
title: Wealthfolio
description: Access checks and backup recovery for Wealthfolio.
when: Read before verifying Wealthfolio access/MCP isolation or restoring a backup.
resource: modules/aspects/services/wealthfolio.nix
tags: [wealthfolio, backup, recovery, runbook]
---

# Wealthfolio

## Access and MCP checks

Restrict access to trusted administrators using Authelia two-factor
authentication. Create one profile per owner. Each profile has its own
database, and the same authenticated session can switch between profiles.

Verify that `portfolio.repparw.com` sends anonymous users to Authelia and
denies anonymous API and MCP requests. Verify that the backend listens on
Epsilon's loopback interface. Use that listener for MCP with a separate token for
each profile and its `X-WF-Profile-Id` header. Keep MCP behind Authelia on
the public hostname.

## Restore a backup

Recover `wealthfolio.tar` from either Restic repository (`offsite` or
`claro`). The archive contains financial data and the encryption key.

1. Stop `wealthfolio.service`.
2. Extract the archive into a root-only directory (`0700`).
3. Ensure the key in `secrets/epsilon/wealthfolio.sops.yaml` matches the
   archived `secret-key`. The restored vault requires the same key.
4. Restore the contents of `data/` into `/var/lib/private/wealthfolio` with
   their original permissions. Start `wealthfolio.service`.
5. Verify profiles, balances, and MCP token isolation.
