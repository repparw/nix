"""Read-only fleet health overview built from existing per-host monitoring facts."""

from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import time

DEFAULT_METRICS_PATH = "/var/lib/fleet-metrics/textfile/fleet-host.prom"
MAX_METRICS_AGE_SECONDS = 300
MAX_BACKUP_AGE_SECONDS = 36 * 3600
SSH_TIMEOUT_SECONDS = 10

_LINE_RE = re.compile(
    r"^([a-zA-Z_:][a-zA-Z0-9_:]*)(?:\{([^}]*)\})?\s+([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?)$"
)
_LABEL_RE = re.compile(r'([a-zA-Z_][a-zA-Z0-9_]*)="((?:\\.|[^"\\])*)"')


def parse_prom(text):
    samples = []
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        match = _LINE_RE.match(line)
        if not match:
            raise ValueError(f"malformed metric line: {line}")
        name, raw_labels, raw_value = match.groups()
        labels = {}
        if raw_labels:
            pos = 0
            while pos < len(raw_labels):
                label_match = _LABEL_RE.match(raw_labels, pos)
                if not label_match:
                    raise ValueError(f"malformed metric labels: {line}")
                key, escaped = label_match.groups()
                labels[key] = json.loads(f'"{escaped}"')
                pos = label_match.end()
                if pos < len(raw_labels):
                    if raw_labels[pos] != ",":
                        raise ValueError(f"malformed metric labels: {line}")
                    pos += 1
        value = float(raw_value)
        if value.is_integer():
            value = int(value)
        samples.append((name, labels, value))
    return samples


def format_duration(seconds):
    if seconds is None:
        return "unknown"
    seconds = max(0, int(seconds))
    if seconds < 120:
        return f"{seconds}s"
    minutes = seconds // 60
    if minutes < 120:
        return f"{minutes}m"
    hours = minutes // 60
    if hours < 48:
        return f"{hours}h"
    return f"{hours // 24}d"


def _unknown_host(host, source, reachable, issue):
    return {
        "host": host,
        "status": "unknown",
        "reachable": reachable,
        "source": source,
        "collected_at": None,
        "age_seconds": None,
        "stale": None,
        "failed_units": None,
        "required_services": None,
        "reboot_required": None,
        "backup": {
            "status": "unknown",
            "last_success_at": None,
            "age_seconds": None,
            "incomplete_exports": None,
        },
        "issues": [issue],
    }


def evaluate_host(host, source, text, now, *, reachable=True, error=None):
    if not reachable or error is not None:
        return _unknown_host(host, source, reachable, error or "unknown error")

    try:
        samples = parse_prom(text)
    except ValueError as exc:
        return _unknown_host(host, source, True, str(exc))

    collected_at = None
    failed_count = None
    failed_units = []
    required_active = []
    required_inactive = []
    reboot_raw = None
    backup_last_success = None
    incomplete_exports = []

    for name, labels, value in samples:
        if name == "fleet_health_collection_timestamp_seconds":
            if labels.get("collector") in (None, "host"):
                collected_at = int(value)
        elif name == "fleet_failed_units":
            failed_count = int(value)
        elif name == "fleet_failed_unit" and value == 1:
            unit = labels.get("name")
            if unit:
                failed_units.append(unit)
        elif name == "fleet_required_unit_active":
            unit = labels.get("name")
            if unit:
                if value == 1:
                    required_active.append(unit)
                else:
                    required_inactive.append(unit)
        elif name == "fleet_reboot_required":
            reboot_raw = int(value)
        elif name == "fleet_backup_last_success_timestamp_seconds":
            backup_last_success = int(value)
        elif name == "fleet_backup_export_complete" and value != 1:
            export = labels.get("export")
            if export:
                incomplete_exports.append(export)

    if None in (collected_at, failed_count, reboot_raw, backup_last_success):
        return _unknown_host(host, source, True, "incomplete monitoring facts")

    failed_units.sort()
    required_active.sort()
    required_inactive.sort()
    incomplete_exports.sort()

    age_seconds = now - collected_at
    stale = age_seconds > MAX_METRICS_AGE_SECONDS or age_seconds < -60
    reboot_required = bool(reboot_raw)

    last_success_at = backup_last_success if backup_last_success > 0 else None
    backup_age = (now - last_success_at) if last_success_at is not None else None
    backup_failed_unit = "restic-backups-offsite.service" in failed_units

    if backup_failed_unit or incomplete_exports:
        backup_status = "failed"
    elif last_success_at is None:
        backup_status = "unknown"
    elif backup_age > MAX_BACKUP_AGE_SECONDS:
        backup_status = "stale"
    else:
        backup_status = "healthy"

    issues = []
    if stale:
        issues.append(f"stale metrics (age {format_duration(age_seconds)})")
    if failed_units:
        issues.append(f"failed units: {', '.join(failed_units)}")
    elif failed_count > 0:
        issues.append(f"failed units: {failed_count}")
    if required_inactive:
        issues.append(f"inactive required services: {', '.join(required_inactive)}")
    if backup_status == "failed":
        if incomplete_exports:
            issues.append(f"incomplete backup exports: {', '.join(incomplete_exports)}")
        else:
            issues.append("backup failed")
    elif backup_status == "unknown":
        issues.append("backup never succeeded")
    elif backup_status == "stale":
        issues.append(f"stale backup (age {format_duration(backup_age)})")

    if stale:
        status = "unknown"
    elif (
        failed_count > 0
        or failed_units
        or required_inactive
        or backup_status == "failed"
    ):
        status = "unhealthy"
    elif backup_status in ("unknown", "stale"):
        status = "unknown"
    else:
        status = "healthy"

    return {
        "host": host,
        "status": status,
        "reachable": True,
        "source": source,
        "collected_at": collected_at,
        "age_seconds": age_seconds,
        "stale": stale,
        "failed_units": failed_units,
        "required_services": {
            "active": required_active,
            "inactive": required_inactive,
        },
        "reboot_required": reboot_required,
        "backup": {
            "status": backup_status,
            "last_success_at": last_success_at,
            "age_seconds": backup_age,
            "incomplete_exports": incomplete_exports,
        },
        "issues": issues,
    }


def read_local_metrics(metrics_path):
    path = Path(metrics_path)
    try:
        return True, path.read_text(), None
    except FileNotFoundError:
        return True, None, "metrics missing"
    except OSError as exc:
        return True, None, f"metrics unreadable: {exc.strerror or exc}"


def read_peer_metrics(address, metrics_path, ssh_bin="ssh", run=subprocess.run):
    cmd = [
        ssh_bin,
        "-o",
        "BatchMode=yes",
        "-o",
        "StrictHostKeyChecking=accept-new",
        "-o",
        "ConnectTimeout=5",
        address,
        "cat",
        metrics_path,
    ]
    try:
        result = run(
            cmd,
            capture_output=True,
            text=True,
            timeout=SSH_TIMEOUT_SECONDS,
            check=False,
        )
    except subprocess.TimeoutExpired:
        return False, None, "unreachable: ssh timed out"
    except OSError as exc:
        return False, None, f"unreachable: {exc.strerror or exc}"

    if result.returncode == 0:
        return True, result.stdout, None

    detail = (result.stderr or result.stdout).strip().splitlines()
    last_line = detail[-1] if detail else f"exit {result.returncode}"
    if result.returncode == 1 and "No such file or directory" in last_line:
        return True, None, "metrics missing"
    if result.returncode == 1 and "Permission denied" in last_line:
        return True, None, f"metrics unreadable: {last_line}"
    return False, None, f"unreachable: {last_line}"


def collect_report(
    hosts,
    *,
    local_host,
    local_only=False,
    metrics_path=DEFAULT_METRICS_PATH,
    now=None,
    ssh_bin="ssh",
    run=subprocess.run,
):
    now = int(time.time()) if now is None else int(now)

    if local_only:
        reachable, text, error = read_local_metrics(metrics_path)
        host_reports = [
            evaluate_host(
                local_host, "local", text, now, reachable=reachable, error=error
            )
        ]
    else:
        ordered_hosts = sorted(hosts)

        def inspect(host):
            if host == local_host:
                reachable, text, error = read_local_metrics(metrics_path)
                return evaluate_host(
                    host, "local", text, now, reachable=reachable, error=error
                )
            reachable, text, error = read_peer_metrics(
                hosts[host], metrics_path, ssh_bin=ssh_bin, run=run
            )
            return evaluate_host(
                host, "ssh", text, now, reachable=reachable, error=error
            )

        if len(ordered_hosts) <= 1:
            host_reports = [inspect(h) for h in ordered_hosts]
        else:
            with ThreadPoolExecutor(max_workers=len(ordered_hosts)) as pool:
                host_reports = list(pool.map(inspect, ordered_hosts))

    statuses = {entry["status"] for entry in host_reports}
    if not host_reports:
        overall = "unknown"
    elif "unhealthy" in statuses:
        overall = "unhealthy"
    elif "unknown" in statuses:
        overall = "unknown"
    else:
        overall = "healthy"

    return {
        "status": overall,
        "generated_at": now,
        "local_only": local_only,
        "hosts": host_reports,
    }


def format_text(report):
    lines = []
    for entry in report["hosts"]:
        host = entry["host"]
        status = entry["status"]
        if entry["collected_at"] is None:
            detail = "; ".join(entry["issues"]) or "unknown"
            lines.append(
                f"{host}\t{status}\tfailed=unknown\trequired=unknown"
                f"\treboot=unknown\tbackup=unknown\tdetail={detail}"
            )
            continue

        failed_units = entry["failed_units"]
        failed = (
            f"{len(failed_units)}({','.join(failed_units)})" if failed_units else "0"
        )

        active = entry["required_services"]["active"]
        inactive = entry["required_services"]["inactive"]
        total = len(active) + len(inactive)
        required = f"{len(active)}/{total}"
        if inactive:
            required += f"({','.join(inactive)})"

        reboot = "yes" if entry["reboot_required"] else "no"

        backup_info = entry["backup"]
        b_status = backup_info["status"]
        b_age = (
            format_duration(backup_info["age_seconds"])
            if backup_info["last_success_at"] is not None
            else "never"
        )
        if b_status == "healthy":
            backup = f"ok({b_age})"
        else:
            backup = f"{b_status}({b_age})"

        age = format_duration(entry["age_seconds"])
        if entry["stale"]:
            age += "(stale)"

        lines.append(
            f"{host}\t{status}\tfailed={failed}\trequired={required}"
            f"\treboot={reboot}\tbackup={backup}\tage={age}"
        )
    return "\n".join(lines) + ("\n" if lines else "")


def main(argv=None):
    args = list(sys.argv[1:] if argv is None else argv)
    hosts_file = None
    json_output = False
    local_only = False

    i = 0
    while i < len(args):
        arg = args[i]
        if arg == "--hosts-file" and i + 1 < len(args):
            hosts_file = args[i + 1]
            i += 2
        elif arg == "--json":
            json_output = True
            i += 1
        elif arg == "--local":
            local_only = True
            i += 1
        else:
            print("usage: fleet health [--json] [--local]", file=sys.stderr)
            return 2

    hosts = json.loads(Path(hosts_file).read_text()) if hosts_file else {}
    local_host = os.environ.get("FLEET_HEALTH_LOCAL_HOST") or socket.gethostname()
    metrics_path = os.environ.get("FLEET_HEALTH_METRICS_PATH") or DEFAULT_METRICS_PATH
    now_env = os.environ.get("FLEET_HEALTH_NOW")
    now = int(now_env) if now_env is not None else None
    ssh_bin = os.environ.get("FLEET_HEALTH_SSH_BIN") or "ssh"

    report = collect_report(
        hosts,
        local_host=local_host,
        local_only=local_only,
        metrics_path=metrics_path,
        now=now,
        ssh_bin=ssh_bin,
    )

    if json_output:
        print(json.dumps(report, indent=2))
    else:
        sys.stdout.write(format_text(report))

    return 0 if report["status"] == "healthy" else 1


if __name__ == "__main__":
    sys.exit(main())
