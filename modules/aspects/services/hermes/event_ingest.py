"""Shared durable intake for validated Hermes fleet events.

The source-specific ingest modules own payload validation and namespace selection.
This module owns the fleet host set, envelope validation, byte limit, CLI entrypoint,
atomic writes, unprivileged receipt storage, and exact-ID ACK.
"""

import argparse
import json
import os
from pathlib import Path
import re
import secrets
import sys
import tempfile

HOSTS = frozenset({"alpha", "pi", "epsilon"})


def _fsync_dir(path):
    directory = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


def validate_envelope(event, required, optional=()):
    required_keys = set(required)
    optional_keys = set(optional)
    if not isinstance(event, dict) or not required_keys <= event.keys():
        raise ValueError("missing event fields")
    if event.keys() - required_keys - optional_keys:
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
    return event


def decode_event(raw, max_bytes, validate):
    if len(raw) > max_bytes:
        raise ValueError("event exceeds size limit")

    def pairs(items):
        result = {}
        for key, value in items:
            if key in result:
                raise ValueError("duplicate event fields")
            result[key] = value
        return result

    return validate(json.loads(raw, object_pairs_hook=pairs))


def private_dir(path, parents=False):
    path.mkdir(mode=0o700, parents=parents, exist_ok=True)
    if path.is_symlink() or not path.is_dir():
        raise ValueError("invalid private directory")
    os.chmod(path, 0o700)
    _fsync_dir(path.parent)


def atomic_write(path, payload):
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=".staged-")
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(json.dumps(payload, sort_keys=True).encode())
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(tmp, path)
        _fsync_dir(path.parent)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def run_cli(ingest_fn, max_bytes):
    try:
        parser = argparse.ArgumentParser()
        parser.add_argument("mode", choices=["ingest"])
        parser.add_argument("--home", type=Path)
        args = parser.parse_args()
        home = args.home or Path(
            os.environ.get("HERMES_HOME", str(Path.home() / ".hermes"))
        )
        os.umask(0o077)
        result = ingest_fn(home, sys.stdin.buffer.read(max_bytes + 1))
        print(json.dumps(result, sort_keys=True))
    except (ValueError, OSError, UnicodeError) as error:
        # Metadata can be attacker-controlled; do not include raw values,
        # tracebacks or arbitrary local filesystem contents in logs.
        print(json.dumps({"error": type(error).__name__}), file=sys.stderr)
        raise SystemExit(1)


def ingest_event(home, raw, namespace, decode):
    event = decode(raw)
    if home.is_symlink() or not home.is_dir():
        raise ValueError("Hermes home is unavailable")
    # The root-owned host command may write only as the unprivileged Hermes user.
    # Enter before dropping privileges: private ancestors can be inaccessible.
    owner = home.stat()
    if os.geteuid() == 0:
        if owner.st_uid == 0:
            raise ValueError("Hermes home must have an unprivileged owner")
        os.chdir(home)
        home = Path(".")
        os.setgroups([])
        os.setgid(owner.st_gid)
        os.setuid(owner.st_uid)

    queue = home / namespace
    private_dir(queue)
    inbox = queue / "inbox"
    private_dir(inbox)
    receipts = queue / "receipts"
    private_dir(receipts)
    destination = inbox / (event["event_id"] + ".json")
    receipt = receipts / destination.name
    canonical = json.dumps(
        event, sort_keys=True, separators=(",", ":"), ensure_ascii=False
    ).encode()

    # Use a relative path after privilege drop; mkstemp resolves private ancestors
    # to an absolute path, which may no longer be accessible.
    temporary = inbox / (".ingest-" + secrets.token_hex(16))
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(canonical)
            stream.flush()
            os.fsync(stream.fileno())
        already_received = False
        try:
            os.link(temporary, receipt)
        except FileExistsError:
            if receipt.is_symlink() or receipt.read_bytes() != canonical:
                raise ValueError("event identity collision")
            already_received = True
        if not already_received:
            try:
                os.link(receipt, destination)
            except FileExistsError:
                if destination.is_symlink() or destination.read_bytes() != canonical:
                    raise ValueError("event identity collision")
            _fsync_dir(receipts)
            _fsync_dir(inbox)
    finally:
        os.unlink(temporary)
    return {"event_id": event["event_id"]}
