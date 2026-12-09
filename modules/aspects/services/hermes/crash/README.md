# Hermes crash intake

The host command `hermes-crash-ingest` accepts one protocol-v1 JSON event on
standard input. It validates the event, drops root privileges to the existing
Hermes home owner, and durably stores private receipts and inbox entries before
returning an acknowledgement. Receipts reject a reused event ID with different
content, including after the inbox has been consumed.

## Hermes-side cron gate and enrollment

This repository owns only the host-side transport and durable inbox intake. The
Hermes-side cron gate (`crash_triage_cron.py`), enrollment script
(`crash_triage_enroll.py`), research prompt, and optional
`crash_known_waits.json` catalog live independently in `repparw/hermes-config`
(`ops-scripts/`) and are deployed into
`/home/repparw/services/hermes/.hermes/scripts/` on Epsilon (owned by shifted
Hermes UID `328025:328025`).

The wpaperd output-removal waiter does not cover the observed Mesa crash and
must not be used to suppress it.

## Troubleshooting

Alpha's `fleet-health-coredumps.service` collects metadata every 15 minutes.
Check `journalctl -u fleet-health-coredumps.service` and
`/var/lib/fleet-health/coredumps-outbox` when intake stops. Its cursor is
independent of delivery receipts: failed SSH delivery retains the event, and
the next run can replay up to 24 hours of history after a missing journal
cursor. Receipts deduplicate replays. Events contain neither process arguments,
environment variables, nor core memory.

On Epsilon, inspect the `Fleet crash triage` cron job's output, `last_error`,
and `last_delivery_error`. Inside Hermes, `.hermes/crash/inbox` contains
pending events and `.hermes/crash/state.json` tracks counts, investigations,
and retries. The host-side state is under
`/home/repparw/services/hermes/.hermes/crash`. Treat it as private.
