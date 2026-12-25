"""Validated host-side crash ingress for Hermes research."""

import re

from event_ingest import decode_event, ingest_event, run_cli, validate_envelope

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
    validate_envelope(event, REQUIRED, OPTIONAL)
    if not isinstance(event["boot_id"], str) or not re.fullmatch(
        r"(?:[0-9a-f]{32}|[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})",
        event["boot_id"],
    ):
        raise ValueError("invalid event identity")
    for field, low, high in [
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


if __name__ == "__main__":
    run_cli(ingest, MAX_BYTES)
