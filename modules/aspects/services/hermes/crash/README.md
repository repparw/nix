# Missing Hermes crash reports

On Alpha, check `journalctl -u fleet-health-coredumps.service` and
`/var/lib/fleet-health/coredumps-outbox`. A journal cursor can advance while
delivery is pending. Preserve queued events on SSH failure or acknowledgement
mismatch. Replaying the same event is safe while [receipts](../event_ingest.py)
are intact.

On Epsilon, check the private `.hermes/crash/inbox` and the **Fleet crash triage**
job's `last_error` and `last_delivery_error`. The host accepts events as the
Hermes home owner. Preserve that ownership across container restores.
Enrollment and investigation policy belong to `repparw/hermes-config`.

Do not suppress the Mesa crash with the wpaperd output-removal exception.
The exception does not cover that failure.
