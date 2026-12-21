---
type: Runbook
title: Release Market Desk on Epsilon
description: Build, stage, verify, and roll back the private Market Desk release.
when: Read before staging or rolling back a Market Desk release.
resource: modules/aspects/services/market-desk.nix
tags: [services, deployment, recovery]
---

# Release Market Desk on Epsilon

Build the pinned Market Desk revision on Epsilon as an unprivileged user.
Stream a Git archive from an authorized checkout into a private temporary
directory on Epsilon. Add a temporary `next.config.mjs` with
`export default { output: "standalone" };`. In the project development
shell, run `pnpm install --frozen-lockfile` and `pnpm build`. Copy
`.next/static` to `.next/standalone/.next/static`.

Stage the standalone tree under `/persist/market-desk/releases/<commit>`
before merging the fleet change that selects it. Keep
`/persist/market-desk` mode 0700 and root-owned. Inside it, keep the
release root-owned and readable by the service in its private mount
namespace. Keep previous releases for rollback. Build each revision in a
fresh directory and publish it with a rename on the same filesystem.

The canonical address is <https://market.repparw.com/>. Cloudflare Access protects
the entire hostname, and Glance probes the same ingress.

After Epsilon activates the release, verify that Cloudflare Access blocks
anonymous GET and POST requests before they reach the desk.
Sign in with an allowed account and open Chart desk from the
scanner. Save a disposable thesis note and verify it after a restart.

The offsite job backs up server thesis notes. The browser keeps its own
watchlist. Restore thesis notes into an isolated cache first and verify the
contents before replacing any live files.

To roll back, revert the fleet PR and activate the validated revision
on Epsilon. A later release rollback can select the preceding local
release. Keep persistent notes in place.
