"""Run native export units before offsite Restic."""

from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import subprocess
import sys
import time

MAX_WORKERS = 4
MAX_STATUS_AGE_SECONDS = 900


def export_quality(spec):
    """Optional producer quality report; degraded is not a complete restore."""
    path = spec.get("statusFile")
    if path is None:
        return {"status": "complete"}
    status_path = Path(path)
    now = time.time()
    if now - status_path.stat().st_mtime > MAX_STATUS_AGE_SECONDS:
        raise ValueError(f"stale native export status: {path}")
    report = json.loads(status_path.read_text())
    if not isinstance(report, dict):
        raise ValueError(f"invalid native export status: {path}")
    status = report.get("status")
    if (
        report.get("schemaVersion") != 1
        or status not in ("complete", "degraded")
        or not isinstance(report.get("databases"), dict)
        or not isinstance(report.get("failures"), list)
    ):
        raise ValueError(f"invalid native export status: {path}")
    if status == "complete":
        marker = status_path.parent / ".export-complete"
        if report["failures"] or not marker.is_file():
            raise ValueError(f"native export is not a verified full generation: {path}")
        marker_stat = marker.stat()
        if not marker_stat.st_size:
            raise ValueError(f"native export is not a verified full generation: {path}")
        if now - marker_stat.st_mtime > MAX_STATUS_AGE_SECONDS:
            raise ValueError(f"stale native export completion marker: {marker}")
        base_dir = status_path.parent.resolve()
        for db_name in report["databases"]:
            if not isinstance(db_name, str) or not db_name:
                raise ValueError(f"invalid native export database path: {db_name!r}")
            db_rel = Path(db_name)
            if db_rel.is_absolute():
                raise ValueError(f"invalid native export database path: {db_name}")
            db_path = (base_dir / db_rel).resolve()
            if db_path == base_dir or not db_path.is_relative_to(base_dir):
                raise ValueError(f"invalid native export database path: {db_name}")
            if not db_path.is_file() or not db_path.stat().st_size:
                raise ValueError(f"native export database missing or empty: {db_name}")
    elif not report["failures"]:
        raise ValueError(f"degraded export has no recorded reason: {path}")
    return report


def run_export(name, spec):
    try:
        command = ["systemctl", "--wait"]
        if spec["machine"] is not None:
            command += ["--machine", spec["machine"]]
        command += ["start", spec["unit"]]
        print(f"Preparing backup export: {name}", flush=True)
        subprocess.run(command, check=True)
        quality = export_quality(spec)
        result = {"status": quality["status"]}
        if quality["status"] == "degraded":
            result["databaseFailures"] = quality.get("failures", [])
            print(
                f"Backup export degraded: {name}: {len(result['databaseFailures'])} databases",
                file=sys.stderr,
                flush=True,
            )
        print(f"Verified {quality['status']} backup export: {name}", flush=True)
        return result
    except (
        OSError,
        ValueError,
        TypeError,
        KeyError,
        subprocess.CalledProcessError,
        RuntimeError,
    ) as error:
        print(f"Backup export failed: {name}: {error}", file=sys.stderr, flush=True)
        return {"status": "failed", "error": str(error)}


def prepare(exports, report_path, max_workers=MAX_WORKERS):
    report = {"startedAt": int(time.time()), "exports": {}, "status": "complete"}
    if exports:
        with ThreadPoolExecutor(max_workers=min(max_workers, len(exports))) as pool:
            for name, result in zip(
                exports, pool.map(run_export, exports, exports.values())
            ):
                if result["status"] != "complete":
                    report["status"] = "incomplete"
                report["exports"][name] = result
    report["finishedAt"] = int(time.time())
    report_path.write_text(json.dumps(report, indent=2) + "\n")


def check(report_path):
    report = json.loads(report_path.read_text())
    if report["status"] != "complete":
        failed = ", ".join(
            name
            for name, result in report["exports"].items()
            if result["status"] != "complete"
        )
        sys.exit(
            f"Offsite snapshot uploaded but incomplete; failed/degraded exports: {failed}"
        )


if __name__ == "__main__":
    if sys.argv[1] == "--check":
        check(Path(sys.argv[2]))
    else:
        prepare(json.loads(Path(sys.argv[1]).read_text()), Path(sys.argv[2]))
