"""Run native export units before offsite Restic."""

from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import subprocess
import sys
import time

MAX_WORKERS = 4


def run_export(name, command):
    try:
        print(f"Preparing backup export: {name}", flush=True)
        subprocess.run(command, check=True)
        print(f"Verified complete backup export: {name}", flush=True)
        return {"status": "complete"}
    except (OSError, subprocess.CalledProcessError) as error:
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
