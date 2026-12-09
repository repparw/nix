# Hermes package-update triage

Turns deployed package-version changes into a weekly, deduplicated research
digest. It reports on packages that actually reached a host, not on what is
available upstream.

## Flow

1. `fleet-update deploy` converges the fleet. After convergence it parses each
   reached host's recorded `nix store diff-closures` output
   (`$FLEET_UPDATE_STATE/diff-<host>.txt`) through
   `modules/scripts/package-update-event.py`, which emits a protocol-v1 event
   containing only relevant packages with a real version transition — filtered
   from the fleet's triage tiers (kernel, Mesa, systemd, Nix, plus Moonshine,
   Steam, Niri, Neovim, Heroic, Jellyfin, Firefox, Chromium, Authelia). Path
   additions and removals, size-only rebuilds, and unknown packages are
   omitted; the raw diff stays on disk.

2. Pi persists each serialized event atomically in a private outbox before
   rollback-root cleanup. Its independent `fleet-package-deliver.timer`
   attempts delivery every five minutes, even when deployment automation is
   paused or no new deployment occurs. Deployment performs no intake SSH call.
   Temporary Epsilon unavailability retains the original event bytes and
   timestamp. Entries leave the outbox only after a valid JSON acknowledgement
   names the exact event ID.

3. `hermes-package-ingest` accepts one protocol-v1 JSON event on standard
   input. It validates the event, drops root privileges to the existing Hermes
   home owner, and durably stores private receipts and inbox entries before
   returning an acknowledgement. Receipts reject a reused event ID with
   different content, including after the inbox has been consumed.

4. The weekly cron gate (`package_triage_cron.py`), enrollment script
   (`package_triage_enroll.py`), research prompt, and optional
   `package_known_waits.json` catalog live independently in
   `repparw/hermes-config` (`ops-scripts/`) and are deployed into
   `/home/repparw/services/hermes/.hermes/scripts/` on Epsilon (owned by
   shifted Hermes UID `328025:328025`).

## Limitations

- Reporting describes packages that actually converged at the named revision;
  hosts that deferred a deployment are not covered until they converge.
- The event carries version metadata only. It does not carry the raw closure
  diff, so Hermes researches the upstream release for the transition it is
  given.
- The weekly schedule is the delivery cadence; a deployment that happens two
  minutes earlier is reported one week earlier at most.
