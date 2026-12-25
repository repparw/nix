---
type: Runbook
title: Gate Hermes retirement
description: Decide what to retain and how to drain work before a separately approved cutover.
when: Read before changing fleet triage routing or stopping Hermes.
resource: modules/aspects/services/hermes.nix
tags: [hermes, monitoring, grafana]
---

# Gate Hermes retirement

Keep the current consumers until cutover is approved. A checkpoint merge
does not update Epsilon. Check live jobs and delivery outcomes again.

- Retire the Desktop watch. [The PR merged](https://github.com/NousResearch/hermes-agent/pull/152168).
  Use T3's native PR wait for future watches.
- Leave Arr paused. Its wrapper applies changes. A read-only replacement
  needs a specific operator decision to support.
- [The upgrade migration](https://github.com/repparw/nix/pull/755) removed
  the package producer. Confirm no other sender remains before closing
  intake and draining the weekly job. Keep its receipts.
- Keep checkpoint recovery while Hermes exists. Verify a private backup
  and a final sanitized checkpoint before retiring the sync job. No other
  service consumes that snapshot as deployment input.

## One notification path

Grafana can page Discord directly. The optional [T3 review](../../modules/aspects/ai/t3code-coredump.mts)
prepares a Loki query for the operator. Test with
`python3 modules/_tests/t3code-coredump.py`. Keep the hook uninstalled
until private delivery, downtime recovery and request retention are approved.
T3 stores webhook inputs. Never forward the Epsilon bearer or raw logs.

1. Record a cutover boundary. Quiesce new work only after verifying the
   replacement signal. Keep the [collector](../../modules/aspects/services/hermes/crash/README.md)
   available to retry old events. Require an empty outbox and reconcile
   exact IDs across seen files, receipts and consumer state. A Loki count
   cannot acknowledge an individual crash.
2. Hold on rejected or pending events, in-flight jobs, failed deliveries
   or unmatched IDs. Verify resolutions and outstanding WhatsApp work.
   Switch one notification owner at a time. For rollback restore the
   previous route and consumer with the original state, without replaying
   previously acknowledged events.
3. Retire or decouple the [receiver](../../modules/aspects/services/grafana-alert-triage.nix)
   before stopping the container. Preserve its mapped ownership and bind
   mount through drain. Keep Discord credentials available independently
   of the Hermes profile. Review desktop, web, session and backup access
   separately before disconnecting WhatsApp.
