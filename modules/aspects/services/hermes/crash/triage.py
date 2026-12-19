"""Validated host-side crash ingress for Hermes research."""

import argparse
import json
import os
from pathlib import Path
import re
import sys

from event_ingest import decode_event, ingest_batch as _ingest_batch, ingest_event

MAX_BYTES = 32768
REQUIRED = {
    "schema_version",
    "event_id",
    "host",
    "boot_id",
    "timestamp_us",
    "pid",
    "uid",
    "executable",
    "signal",
    "count",
}
OPTIONAL = {"unit", "frame_signature"}


def validate(event):
    if not isinstance(event, dict) or not REQUIRED <= event.keys():
        raise ValueError("missing event fields")
    if event.keys() - REQUIRED - OPTIONAL:
        raise ValueError("unknown event fields")
    if type(event["schema_version"]) is not int or event["schema_version"] != 1:
        raise ValueError("unsupported event schema")
    if not isinstance(event["host"], str) or event["host"] not in {
        "alpha",
        "pi",
        "epsilon",
    }:
        raise ValueError("unknown host")
    for field, pattern in [
        ("event_id", r"[0-9a-f]{64}"),
        ("boot_id", r"(?:[0-9a-f]{32}|[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})"),
    ]:
        if not isinstance(event[field], str) or not re.fullmatch(pattern, event[field]):
            raise ValueError("invalid event identity")
    for field, low, high in [
        ("timestamp_us", 1, 2**63 - 1),
        ("pid", 1, 2**31 - 1),
        ("uid", 0, 2**32 - 1),
        ("signal", 1, 64),
        ("count", 1, 1000000),
    ]:
        if type(event[field]) is not int or not low <= event[field] <= high:
            raise ValueError("invalid numeric field")
    executable = event["executable"]
    if (
        not isinstance(executable, str)
        or not 1 <= len(executable) <= 1024
        or not executable.startswith("/")
        or any(ord(c) < 32 or ord(c) == 127 for c in executable)
        or any(p in {".", ".."} for p in executable.split("/"))
    ):
        raise ValueError("invalid executable path")
    unit = event.get("unit", "")
    if (
        not isinstance(unit, str)
        or len(unit) > 255
        or (unit and not re.fullmatch(r"[a-zA-Z0-9@._:\-]+", unit))
    ):
        raise ValueError("invalid unit")
    frames = event.get("frame_signature", "")
    if (
        not isinstance(frames, str)
        or len(frames) > 4000
        or any((ord(c) < 32 and c not in "\n\t") or ord(c) == 127 for c in frames)
    ):
        raise ValueError("invalid frame signature")
    return event


def decode(raw):
    return decode_event(raw, MAX_BYTES, validate)


def ingest(home, raw):
    return ingest_event(home, raw, "crash", decode)


def ingest_batch(home, lines, on_ack=None):
    return _ingest_batch(home, lines, "crash", decode, on_ack=on_ack)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=["ingest"])
    parser.add_argument("--home", type=Path)
    parser.add_argument("--batch", action="store_true")
    args = parser.parse_args()
    home = args.home or Path(
        os.environ.get("HERMES_HOME", str(Path.home() / ".hermes"))
    )
    os.umask(0o077)
    if args.batch:
        lines = iter(lambda: sys.stdin.buffer.readline(MAX_BYTES + 2), b"")
        ingest_batch(
            home,
            lines,
            on_ack=lambda ack: print(json.dumps(ack, sort_keys=True), flush=True),
        )
    else:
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
