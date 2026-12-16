"""Stage urlwatch changes until the corresponding Discord report is queued."""

import fcntl
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time


def check_pages(state, urls, config):
    cache = state / "cache.db"
    with tempfile.TemporaryDirectory(dir=state) as directory:
        work = Path(directory)
        staged = work / "cache.db"
        if cache.exists():
            shutil.copyfile(cache, staged)
        result = subprocess.run(
            ["urlwatch", "--urls", urls, "--config", config, "--cache", staged],
            stdout=subprocess.PIPE,
            text=True,
            check=True,
        )
        # urlwatch commits changes before reporting. Queue the report before advancing our cache.
        report = result.stdout.strip()
        if report:
            pending = work / "report"
            pending.write_text(report)
            pending.replace(state / f"pending-{time.time_ns()}.txt")
        staged.replace(cache)


def deliver(state, discord):
    for pending in sorted(state.glob("pending-*.txt")):
        text = pending.read_text().replace("@", "@\u200b")
        encoded = text.encode("utf-16-le")
        if len(encoded) > 4000:
            text = encoded[:3998].decode("utf-16-le", errors="ignore") + "…"
        try:
            subprocess.run([discord, "post", text], check=True, timeout=60)
        except (OSError, subprocess.SubprocessError):
            raise SystemExit(
                f"Discord delivery failed. Retained {pending.name} for retry."
            ) from None
        pending.unlink()


def main(config, urls, state, discord):
    os.umask(0o077)
    with (state / "urlwatch.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        try:
            check_pages(state, urls, config)
        finally:
            deliver(state, discord)


if __name__ == "__main__":
    config, urls, action, target = sys.argv[1:]
    if action == "--test-filter":
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run(
                [
                    "urlwatch",
                    "--urls",
                    urls,
                    "--config",
                    config,
                    "--cache",
                    Path(tmp) / "cache.db",
                    "--test-filter",
                    target,
                ]
            )
            sys.exit(result.returncode)
    else:
        main(Path(config), Path(urls), Path(action), Path(target))
