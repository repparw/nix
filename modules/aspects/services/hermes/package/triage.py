"""Validated host-side package-update ingress for Hermes research.

Mirrors the Hermes crash intake: the host command `hermes-package-ingest`
accepts one protocol-v1 JSON event on standard input, validates it, drops
privileges to the Hermes home owner, and durably stores receipts and inbox
entries before acknowledging. Receipts reject a reused event ID with different
content, including after the inbox has been consumed.
"""

import argparse
import json
import os
from pathlib import Path
import re
import sys

from event_ingest import decode_event, ingest_event

MAX_BYTES = 32768
MAX_PACKAGES = 32
REQUIRED = {
    "schema_version",
    "event_id",
    "host",
    "timestamp_us",
    "revision",
    "packages",
}
HOSTS = {"alpha", "pi", "epsilon"}


def validate(event):
    if not isinstance(event, dict) or not REQUIRED <= event.keys():
        raise ValueError("missing event fields")
    if event.keys() - REQUIRED:
        raise ValueError("unknown event fields")
    if type(event["schema_version"]) is not int or event["schema_version"] != 1:
        raise ValueError("unsupported event schema")
    if not isinstance(event["host"], str) or event["host"] not in HOSTS:
        raise ValueError("unknown host")
    if not isinstance(event["event_id"], str) or not re.fullmatch(
        r"[0-9a-f]{64}", event["event_id"]
    ):
        raise ValueError("invalid event identity")
    if (
        type(event["timestamp_us"]) is not int
        or not 1 <= event["timestamp_us"] <= 2**63 - 1
    ):
        raise ValueError("invalid timestamp")
    revision = event["revision"]
    if (
        not isinstance(revision, str)
        or not 1 <= len(revision) <= 128
        or not re.fullmatch(r"[0-9a-zA-Z][0-9a-zA-Z._-]*", revision)
    ):
        raise ValueError("invalid configuration revision")
    packages = event["packages"]
    if not isinstance(packages, list) or not 1 <= len(packages) <= MAX_PACKAGES:
        raise ValueError("invalid package list")
    seen = set()
    for package in packages:
        if not isinstance(package, dict) or package.keys() != {"name", "from", "to"}:
            raise ValueError("invalid package entry")
        for key in ("name", "from", "to"):
            value = package[key]
            if (
                not isinstance(value, str)
                or not 0 <= len(value) <= 128
                or value != value.strip()
                or any(ord(c) < 32 or ord(c) == 127 for c in value)
            ):
                raise ValueError("invalid package field")
        if not package["name"] or package["name"] in seen:
            raise ValueError("invalid or duplicate package name")
        seen.add(package["name"])
    return event


def decode(raw):
    return decode_event(raw, MAX_BYTES, validate)


def ingest(home, raw):
    return ingest_event(home, raw, "package-updates", decode)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=["ingest"])
    parser.add_argument("--home", type=Path)
    args = parser.parse_args()
    home = args.home or Path(
        os.environ.get("HERMES_HOME", str(Path.home() / ".hermes"))
    )
    os.umask(0o077)
    result = ingest(home, sys.stdin.buffer.read(MAX_BYTES + 1))
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, UnicodeError) as error:
        # Metadata can be attacker-controlled; do not include raw values,
        # tracebacks or arbitrary local filesystem contents in logs.
        print(json.dumps({"error": type(error).__name__}), file=sys.stderr)
        raise SystemExit(1)
