"""Validated host-side package-update ingress for Hermes research.

Mirrors the Hermes crash intake: the host command `hermes-package-ingest`
accepts one protocol-v1 JSON event on standard input, validates it, drops
privileges to the Hermes home owner, and durably stores receipts and inbox
entries before acknowledging. Receipts reject a reused event ID with different
content, including after the inbox has been consumed.
"""

import re

from event_ingest import decode_event, ingest_event, run_cli, validate_envelope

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


def validate(event):
    validate_envelope(event, REQUIRED)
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


if __name__ == "__main__":
    run_cli(ingest, MAX_BYTES)
