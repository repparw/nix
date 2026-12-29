"""Run urlwatch against slug-keyed watchers and retry undelivered Discord reports."""

import fcntl
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlsplit

HERE = Path(__file__).parent
EXTRACTORS = {
    "eightBitdoUltimate2cFirmware": "extract-8bitdo.py",
    "nixosReleaseChanges": "extract-nixos-release.py",
}


def jobs(defaults, overrides, work):
    watchers = {item["slug"]: item for item in json.loads(defaults.read_text())}
    entries = json.loads(overrides.read_text())
    if not isinstance(entries, list):
        raise ValueError("change-watchers.json must contain an array")
    seen = set()
    for item in entries:
        slug = item["slug"]
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}", slug) or slug in seen:
            raise ValueError("Invalid or duplicate watcher slug")
        if not isinstance(item.get("enabled", True), bool):
            raise ValueError(f"{slug}: expected boolean enabled")
        seen.add(slug)
        watchers[slug] = item

    for slug, item in watchers.items():
        if not item.get("enabled", True):
            continue
        url = item["url"]
        target = item.get("fetchUrl", url)
        for address in (url, target):
            parsed = urlsplit(address)
            if parsed.scheme not in ("http", "https") or not parsed.hostname:
                raise ValueError(f"{slug}: expected an HTTP(S) URL")
        timeout = item.get("timeoutMs", 30000) / 1000
        if not 0 < timeout <= 300:
            raise ValueError(f"{slug}: invalid timeout")
        if item["mode"] == "extractor":
            command = [sys.executable, str(HERE / EXTRACTORS[item["extractor"]])]
            if item["extractor"] == "eightBitdoUltimate2cFirmware":
                # Apply overrides once, then give each device its own urlwatch cache key.
                visible = urlsplit(url)
                for device, kind in (("controller", "75"), ("receiver", "76")):
                    query = f"{visible.query}&device={device}".lstrip("&")
                    yield json.dumps(
                        {
                            "name": f"{item.get('label', slug)} ({device}, unverified HTTP)",
                            "user_visible_url": visible._replace(query=query).geturl(),
                            "command": shlex.join(
                                [*command, target, kind, str(timeout)]
                            ),
                        }
                    )
                continue
        elif item["mode"] == "regex":
            spec = work / f"{slug}.json"
            spec.write_text(json.dumps(item))
            command = ["node", str(HERE / "extract-regex.mjs"), str(spec)]
        else:
            raise ValueError(f"{slug}: unknown extraction mode")
        job = {
            "name": item.get("label", slug),
            "user_visible_url": url,
            "filter": [{"shellpipe": shlex.join(command)}],
        }
        headers = item.get("headers", {})
        method = item.get("method", "GET")
        if item.get("fetcher") == "curl":
            args = ["curl", "-fsSL", "--max-time", str(timeout), "--request", method]
            if headers:
                header_file = work / f"{slug}.headers"
                header_file.write_text(
                    "".join(f"{k}: {v}\n" for k, v in headers.items())
                )
                args.extend(["--header", f"@{header_file}"])
            job["command"] = shlex.join([*args, "--", target])
        else:
            job.update(url=target, headers=headers, method=method, timeout=timeout)
        yield json.dumps(job)


def check_pages(state, defaults, config):
    cache = state / "cache.db"
    with tempfile.TemporaryDirectory(dir=state) as directory:
        work = Path(directory)
        urls = work / "jobs.yaml"
        urls.write_text(
            "\n---\n".join(jobs(defaults, state / "change-watchers.json", work))
        )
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


def main(defaults, config, state, discord):
    os.umask(0o077)
    with (state / "urlwatch.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        try:
            check_pages(state, defaults, config)
        finally:
            deliver(state, discord)


if __name__ == "__main__":
    main(*map(Path, sys.argv[1:]))
