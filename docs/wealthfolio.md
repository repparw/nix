# Wealthfolio

Wealthfolio is a single-operator portfolio tracker. Profiles use separate
databases, but an authenticated web session is not bound to a profile.
Only grant the finance hostname to the trusted administrator group. Do not
treat profile passwords as multi-user authorization.

## Initial setup

Before merging the deployment, provision a new SOPS-encrypted
`secrets/wealthfolio-alpha.sops.yaml` with the YAML key
`wealthfolioKey` containing the output of `openssl rand -base64 32`.
Use the repository's existing SOPS workflow and never commit the plaintext
key. Do not regenerate this key for an existing installation.

After activation, verify the hostname resolves through the existing edge
tunnel and that unauthenticated requests redirect to Authelia. Check that
direct connections to the forwarding port from a non-edge tailnet peer fail.
Do not import private data until these checks pass. Local MCP clients should
use the loopback listener and separate profile-scoped PATs; do not create
an unauthenticated public MCP bypass.

Create one profile per owner and configure each profile's custom price
providers before importing transactions. The following inputs were verified
against Wealthfolio 3.13.1 using synthetic fixtures:

| Provider | URL template | Price JSONPath | Date JSONPath | Modifier |
| --- | --- | --- | --- | --- |
| BYMA stocks | `https://data912.com/historical/stocks/{SYMBOL}` | `$[*].c` | `$[*].date` | none |
| CEDEARs | `https://data912.com/historical/cedears/{SYMBOL}` | `$[*].c` | `$[*].date` | none |
| Bonds | `https://data912.com/historical/bonds/{SYMBOL}` | `$[*].c` | `$[*].date` | factor 0.01 |
| Historical MEP | `https://api.argentinadatos.com/v1/cotizaciones/dolares/bolsa` | `$[*].venta` | `$[*].fecha` | invert |

Date format: `%Y-%m-%d`. For same-day MEP, use
`https://dolarapi.com/v1/dolares/bolsa` with the sale price and inversion,
after verifying the latest-provider extraction format. Use USD base currency
and assign the MEP provider to `FX:ARS/USD`; do not allow Yahoo's official
ARS/USD rate to contaminate the series. Use the local exchange and currency
to distinguish a CEDEAR from its US underlying. For bonds, verify nominal
quantity and per-100 quotation conversion before importing.

Keep the service process in UTC until the observed midnight-UTC historical
quote date shift is fixed and regression-tested. Check returns independently
with the actual dates used in the portfolio.

Record caucion commissions as separate fee activities because a fee attached
to an interest activity was ignored in the trial. Bond principal repayments
can be represented as sales at the contractual repayment price; this changes
capital-gain classification, so do not use that representation as a tax
report. Reconcile against broker statements before trusting balances and
returns. Import mappings were verified against synthetic IEB+ style data,
not a real export.

## Recovery

The backup export stops the edge socket and Wealthfolio briefly, copies the
quiescent state, restarts the service, and publishes one root-only archive
containing the state directory and its encryption key. Both Restic
repositories should capture that archive. Treat the archive and its key
as sensitive; never expose them through the web server.

Before restoring, stop the edge socket, proxy service and Wealthfolio.
Extract an archive into a root-only temporary directory; restore the matching
SOPS key first, then restore the entire `data/` directory into the
Wealthfolio state directory, preserving the service's expected permissions
and ownership. Do not start the service with a different key. Confirm
profiles, balances and MCP token isolation before re-enabling the edge.
Perform an actual restore drill with a disposable instance before migrating
the real portfolios.
