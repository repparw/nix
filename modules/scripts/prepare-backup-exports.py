"""Run native export units before offsite Restic."""

import argparse
import json
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

DEFAULT_MAX_WORKERS = 4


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


def _run_export(name, spec, log):
    try:
        command = ["systemctl", "--wait"]
        if spec["machine"] is not None:
            command += ["--machine", spec["machine"]]
        command += ["start", spec["unit"]]
        log(f"Preparing backup export: {name}")
        subprocess.run(command, check=True)
        quality = export_quality(spec)
        result = {"status": quality["status"]}
        if quality["status"] == "degraded":
            result["databaseFailures"] = quality.get("failures", [])
            log(
                f"Backup export degraded: {name}: {len(result['databaseFailures'])} databases",
                file=sys.stderr,
            )
        log(f"Verified {quality['status']} backup export: {name}")
        return result
    except (
        OSError,
        ValueError,
        TypeError,
        KeyError,
        subprocess.CalledProcessError,
        RuntimeError,
    ) as error:
        log(f"Backup export failed: {name}: {error}", file=sys.stderr)
        return {"status": "failed", "error": str(error)}


def prepare(exports, report_path, *, max_workers=DEFAULT_MAX_WORKERS):
    if max_workers < 1:
        raise ValueError("max_workers must be at least 1")

    report_path = Path(report_path)
    report = {"startedAt": int(time.time()), "exports": {}, "status": "complete"}
    log_lock = threading.Lock()

    def log(message, *, file=sys.stdout):
        with log_lock:
            print(message, file=file, flush=True)

    if exports:
        worker_count = min(max_workers, len(exports))
        with ThreadPoolExecutor(max_workers=worker_count) as executor:
            futures = {
                name: executor.submit(_run_export, name, spec, log)
                for name, spec in exports.items()
            }
            for name in exports:
                result = futures[name].result()
                if result["status"] != "complete":
                    report["status"] = "incomplete"
                report["exports"][name] = result

    report["finishedAt"] = int(time.time())
    report_path.write_text(json.dumps(report, indent=2) + "\n")


def check(report_path):
    report = json.loads(Path(report_path).read_text())
    if report["status"] != "complete":
        failed = ", ".join(
            name
            for name, result in report["exports"].items()
            if result["status"] != "complete"
        )
        sys.exit(
            f"Offsite snapshot uploaded but incomplete; failed/degraded exports: {failed}"
        )


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--check",
        metavar="REPORT",
        type=Path,
        help="Verify a written backup export report.",
    )
    parser.add_argument(
        "exports",
        nargs="?",
        type=Path,
        help="Path to JSON export declarations.",
    )
    parser.add_argument(
        "report",
        nargs="?",
        type=Path,
        help="Path to write the export report.",
    )
    parser.add_argument(
        "--max-workers",
        type=int,
        default=DEFAULT_MAX_WORKERS,
        help=f"Maximum concurrent export units (default: {DEFAULT_MAX_WORKERS}).",
    )
    args = parser.parse_args(argv)
    if args.check is None:
        if args.exports is None or args.report is None:
            parser.error("exports and report paths are required unless --check is used")
        if args.max_workers < 1:
            parser.error("--max-workers must be at least 1")
    return args


def main(argv=None):
    args = parse_args(argv)
    if args.check is not None:
        check(args.check)
    else:
        prepare(
            json.loads(args.exports.read_text()),
            args.report,
            max_workers=args.max_workers,
        )


if __name__ == "__main__":
    main()
