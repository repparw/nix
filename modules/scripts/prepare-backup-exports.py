"""Run native export units before offsite Restic."""

from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import subprocess
import sys
import time

MAX_WORKERS = 4


def export_quality(spec):
    """Optional producer quality report; degraded is not a complete restore."""
    path = spec.get("statusFile")
    if path is None:
        return {"status": "complete"}
    status_path = Path(path)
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
        if report["failures"] or not marker.is_file() or not marker.stat().st_size:
            raise ValueError(f"native export is not a verified full generation: {path}")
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
