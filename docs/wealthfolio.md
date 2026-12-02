---
type: Runbook
title: Wealthfolio
description: Security boundaries, Argentine market-data provider setup, accounting caveats, and recovery procedure for Wealthfolio on Alpha.
when: Read when provisioning profiles or custom market-data providers, reconciling Argentine instruments, or restoring a Wealthfolio backup.
resource: modules/aspects/services/wealthfolio.nix
tags: [wealthfolio, finance, alpha, backup, recovery, runbook]
---

# Wealthfolio

Wealthfolio is a single-operator portfolio tracker. Profiles use separate
SQLite databases (`profiles/<uuid>/app.db`), but an authenticated web session
is not bound to a profile. Only grant the finance hostname to the trusted
administrator group. Do not treat profile passwords as multi-user
authorization.

## Initial setup

`secrets/wealthfolio-alpha.sops.yaml` stores `wealthfolioKey` (32 random bytes,
base64-encoded). Never commit plaintext or rotate this key for an existing
installation: losing it makes `secrets.json` (and any encrypted DB)
unrecoverable.

After activation, verify `finance.repparw.com` resolves through the Epsilon
edge tunnel and that unauthenticated requests redirect to Authelia two-factor
login. Confirm direct connections to Alpha's edge forwarding port from any
non-edge tailnet peer fail. Do not import private data until these checks pass.
Local MCP clients should target Alpha's loopback listener with separate
profile-scoped PATs (`X-WF-Profile-Id`); do not add a public `/mcp` bypass.

Create one profile per owner and configure each profile's custom price
providers (`CUSTOM_SCRAPER`) before importing transactions. The following
no-code definitions were verified against Wealthfolio 3.13.1 using synthetic
fixtures:

| Provider       | URL template                                                   | Price JSONPath | Date JSONPath | Modifier       |
| -------------- | -------------------------------------------------------------- | -------------- | ------------- | -------------- |
| BYMA stocks    | `https://data912.com/historical/stocks/{SYMBOL}`               | `$[*].c`       | `$[*].date`   | none           |
| CEDEARs        | `https://data912.com/historical/cedears/{SYMBOL}`              | `$[*].c`       | `$[*].date`   | none           |
| Bonds          | `https://data912.com/historical/bonds/{SYMBOL}`                | `$[*].c`       | `$[*].date`   | `factor: 0.01` |
| Historical MEP | `https://api.argentinadatos.com/v1/cotizaciones/dolares/bolsa` | `$[*].venta`   | `$[*].fecha`  | `invert: true` |

Date format: `%Y-%m-%d`. For same-day MEP, pair the historical source with a
`latest` source against `https://dolarapi.com/v1/dolares/bolsa` (`$.venta`,
`invert: true`). Use USD base currency and bind the auto-created `FX:ARS/USD`
asset to the MEP custom provider so Yahoo's official `ARS=X` rate does not
contaminate the series. Keep a daily MEP series (not sparse manual dates):
Wealthfolio's `FxService` uses nearest-date lookup (`get_rate_nearest`), which
can look forward across multi-day FX gaps. Keep `TZ=UTC` on the service
process.

Use exchange `XBUE` and currency `ARS` to distinguish CEDEARs from US
underlyings. For bonds quoted per 100 nominal, `factor: 0.01` normalizes quotes
to per-1-nominal units; verify nominal quantities before importing.

Record caución commissions as separate `FEE` activities: in Wealthfolio 3.13.1,
a `fee` attached to an `INTEREST` activity is not deducted from cash (related
upstream issue `#1336`). Bond principal amortizations have no native activity
type and can be modeled as `SELL` at par (`1.00`), which classifies the
spread against cost basis as realized gain—do not treat that output as a tax
report. Reconcile against broker statements before relying on balances or
returns.

## Recovery

`wealthfolio-backup.service` takes zero-downtime online SQLite snapshots
(`VACUUM INTO` + `PRAGMA quick_check`) of every profile database alongside
`profiles.json`, `secrets.json`, and `secret-key`, publishing one root-only
archive (`wealthfolio.tar`) under Alpha's Restic staging lock. Both Restic
repositories (`offsite` and `claro`) back up that archive. Treat the archive
and its key as sensitive; never expose them through the web server.

Before restoring:

1. Stop `wealthfolio-edge.socket`, `wealthfolio-edge.service`, and `wealthfolio.service`.
2. Extract `wealthfolio.tar` into a root-only temporary directory (`0700`).
3. Ensure `secrets/wealthfolio-alpha.sops.yaml` matches the archived `secret-key`
   before starting the service; never start with a different key.
4. Restore `data/` into Wealthfolio's state directory preserving permissions,
   then start `wealthfolio.service` and `wealthfolio-edge.socket`.
5. Verify profiles, balances, and MCP PAT isolation before resuming normal use.
