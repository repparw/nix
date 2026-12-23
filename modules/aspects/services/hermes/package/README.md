# Missing Hermes package reports

Installing `hermes-package-ingest` on Epsilon does not establish that a host
sends deployment events. Verify a producer sent the version change before
debugging the digest. An upstream release alone is insufficient.

Check the private `.hermes/package-updates/inbox` and matching receipts.
An acknowledgement confirms [intake](../event_ingest.py), not delivery of a
digest. Keep receipts when recovering the queue so a retry cannot reprocess
consumed events. Investigate reused IDs with different payloads.

The consumer and its enrollment live in `repparw/hermes-config` under
`ops-scripts/`. Check them separately from the host command.
