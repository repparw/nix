---
type: Runbook
title: Wealthfolio
description: Access checks, Argentine accounting conventions, and backup recovery.
when: Read before importing transactions or restoring Wealthfolio.
resource: modules/aspects/services/wealthfolio.nix
tags: [wealthfolio, finance, backup, recovery, runbook]
---

# Wealthfolio

## Before the first import

Keep the Cloudflare Access allowlist limited to trusted administrators.
Create one profile per owner. Each profile has its own
database, and the same authenticated session can switch between profiles.

Verify that `portfolio.repparw.com` redirects signed-out users to Cloudflare
Access and blocks anonymous MCP and private API requests. The authentication
status endpoint is an intentional health check exception. Verify that the backend listens on
Epsilon's loopback interface. Use that listener for MCP with a separate token for
each profile and its `X-WF-Profile-Id` header. Keep MCP behind Cloudflare Access on
the public hostname.

## Argentine trades and prices

Configure `CUSTOM_SCRAPER` in each profile. These settings were tested with
synthetic data on Wealthfolio 3.13.1.

| Provider       | URL                                                            | Price        | Date         | Modifier       |
| -------------- | -------------------------------------------------------------- | ------------ | ------------ | -------------- |
| BYMA stocks    | `https://data912.com/historical/stocks/{SYMBOL}`               | `$[*].c`     | `$[*].date`  |                |
| CEDEARs        | `https://data912.com/historical/cedears/{SYMBOL}`              | `$[*].c`     | `$[*].date`  |                |
| Bonds          | `https://data912.com/historical/bonds/{SYMBOL}`                | `$[*].c`     | `$[*].date`  | `factor: 0.01` |
| Historical MEP | `https://api.argentinadatos.com/v1/cotizaciones/dolares/bolsa` | `$[*].venta` | `$[*].fecha` | `invert: true` |

Use date format `%Y-%m-%d`. For same-day MEP, add a `latest` source at
`https://dolarapi.com/v1/dolares/bolsa` with price path `$.venta` and
`invert: true`.

- Use USD as the base currency and bind `FX:ARS/USD` to the MEP provider
  to avoid Yahoo's official rate. Keep the daily series complete because
  nearest-date lookup can use a later quote across a gap.
- Use `XBUE` and `ARS` for CEDEARs. For bonds, confirm that quantities
  use nominal units. The quote factor converts prices per 100 nominal
  to prices per unit.
- Record caución commissions as separate `FEE` entries. In 3.13.1,
  fees attached to `INTEREST` do not reduce cash.
- Record bond principal amortization as a `SELL` at par (`1.00`).
  Wealthfolio books the difference from cost basis as realized gain.
  Reconcile balances and returns against broker statements. Use broker
  statements for tax reporting.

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
