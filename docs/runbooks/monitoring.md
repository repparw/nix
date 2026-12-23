---
type: Runbook
title: Diagnose fleet observability
description: Diagnose missing telemetry, TLS probe failures and repeated log uploads.
when: Read when metrics, logs or HTTPS probes look wrong.
resource: modules/aspects/monitoring.nix
tags: [monitoring, grafana, cloud, alloy, journald]
---

# Diagnose fleet observability

Check [Grafana Cloud](https://github.com/repparw/grafana#readme) for a fresh
sample from the affected host. A successful write or healthy Cloud endpoint
does not establish that queries work. Missing data leaves host health unknown.

## Check delivery

On the affected host, inspect Alloy's journal and local counters. Keep the
output private. Journal filters cannot recognize arbitrary sensitive text.

```sh
journalctl -u alloy --since "30 minutes ago" --no-pager
curl -fsS http://127.0.0.1:12345/metrics
```

Compare queue, retry and drop counters with `up` and `node_uname_info` in Cloud.
Sleeping disks retain their last observation. Check its timestamp before
acting on a low-space alert. For quota issues, check `grafanacloud-usage`.
Repeated batches count toward received bytes even when stored volume looks flat.

## Check an HTTPS route

Keep the hostname in the URL. A direct IP probe can fail strict TLS server
name checks before it reaches a healthy backend. Test Home Assistant through
public DNS. Use the second command on Pi to isolate its local Jellyfin edge.

```sh
curl -fsS -o /dev/null -w '%{http_code}\n' https://home.repparw.com/
curl -fsS --resolve jellyfin.repparw.com:443:127.0.0.1 \
  -o /dev/null -w '%{http_code}\n' https://jellyfin.repparw.com/health
```

## Recover a stuck write-ahead log

After a disk fills, suspect a damaged WAL if `loki_write_sent_bytes_total`
outpaces journal volume, `loki_write_batch_retries_total` rises and the reader
repeatedly reports the same segment.

```sh
journalctl -u alloy --since "1 hour ago" --no-pager | grep -i "error tailing WAL"
```

Get authorization before stopping Alloy. [Restarting during an outage can lose logs](https://github.com/grafana/alloy/issues/7112).
Confirm the affected path and available space while the writer is stopped.

```sh
systemctl stop alloy
wal=/var/lib/private/alloy/data-path/loki.write.cloud/wal
df -h "$wal"
ls -ld "$wal"
```

Only discard a confirmed damaged log with explicit approval to lose its unsent
entries. Otherwise preserve it for recovery. Restart with `systemctl start alloy`
and verify that retries settle and new entries appear in Cloud. Test notification
delivery separately.
