# Grafana Cloud incident triage

Keep Discord delivery independent of Hermes. The [receiver](../../grafana-alert-triage.nix)
accepts untrusted alert text for diagnosis only. Never give the triage job
repair privileges, host SSH keys or Grafana credentials.

## Enroll and verify

1. In Grafana Cloud, add a POST webhook to the existing Discord contact point
   at `https://repparw.com/hooks/grafana`. Set **Authentication Header Scheme**
   to `Bearer` and put the dedicated [Epsilon](../../../../hosts/epsilon.nix)
   SOPS token in **Authentication Header Credentials**. Keep it out of the URL.
   Leave **Disable resolved message** off so resolution cancels pending work.
2. Enroll `ops-scripts/alert_triage_enroll.py` from `repparw/hermes-config`
   in the Hermes Python environment. Deploying the receiver alone cannot
   configure Grafana or enroll the consumer.
3. Use a custom firing test with `host=epsilon`, `service=test` and
   `agent_triage=true`. HTTP 202 can mean the [filter](triage.py) ignored
   the alert. Check the receiver journal, private event queue, Hermes job and
   notification delivery. Send a matching resolution and verify cancellation
   of any pending work. Confirm Discord still receives alerts.

Do not trigger a real incident to test delivery. A diagnosis based only on
alert text needs independent verification on the affected host.
