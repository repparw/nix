"""Run native export units before offsite Restic."""

from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import subprocess
import sys
import time


def run_export(name, command):
    try:
        print(f"Preparing backup export: {name}", flush=True)
        subprocess.run(command, check=True)
        print(f"Verified complete backup export: {name}", flush=True)
        return {"status": "complete"}
    except (OSError, subprocess.CalledProcessError) as error:
        print(f"Backup export failed: {name}: {error}", file=sys.stderr, flush=True)
        return {"status": "failed", "error": str(error)}


def prepare(exports, report_path):
    started = int(time.time())
    with ThreadPoolExecutor(max_workers=4) as pool:
        results = dict(zip(exports, pool.map(run_export, exports, exports.values())))
    complete = all(result["status"] == "complete" for result in results.values())
    report = {
        "startedAt": started,
        "finishedAt": int(time.time()),
        "exports": results,
        "status": "complete" if complete else "incomplete",
    }
    report_path.write_text(json.dumps(report, indent=2) + "\n")


if __name__ == "__main__":
    prepare(json.loads(Path(sys.argv[1]).read_text()), Path(sys.argv[2]))
