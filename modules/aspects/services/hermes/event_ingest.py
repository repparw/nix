"""Shared durable intake for validated Hermes fleet events.

The source-specific ingest modules own validation and namespace selection.
This module owns the byte limit, unprivileged receipt storage, and exact-ID ACK.
"""

import json
import os
from pathlib import Path
import secrets


def _fsync_dir(path):
    directory = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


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


def private_dir(path):
    path.mkdir(mode=0o700, exist_ok=True)
    if path.is_symlink() or not path.is_dir():
        raise ValueError("invalid private directory")
    os.chmod(path, 0o700)
    _fsync_dir(path.parent)


MAX_BATCH = 128


def _prepare_queue(home, namespace):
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
    return inbox, receipts


def _store_event(inbox, receipts, event):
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
    finally:
        os.unlink(temporary)
    return event["event_id"], not already_received


def _iter_lines(lines, max_bytes):
    if max_bytes is not None and hasattr(lines, "readline"):
        while True:
            line = lines.readline(max_bytes + 2)
            if not line:
                break
            yield line
    else:
        yield from lines


def ingest_event(home, raw, namespace, decode):
    event = decode(raw)
    inbox, receipts = _prepare_queue(home, namespace)
    event_id, stored_new = _store_event(inbox, receipts, event)
    if stored_new:
        _fsync_dir(receipts)
        _fsync_dir(inbox)
    return {"event_id": event_id}


def ingest_batch(
    home, lines, namespace, decode, *, max_batch=MAX_BATCH, max_bytes=None, on_ack=None
):
    inbox, receipts = _prepare_queue(home, namespace)
    acks = []
    stored_new = False
    try:
        for line in _iter_lines(lines, max_bytes):
            raw = line.encode() if isinstance(line, str) else line
            raw = raw.rstrip(b"\r\n")
            if not raw:
                continue
            if len(acks) >= max_batch:
                raise ValueError("batch exceeds size limit")
            event = decode(raw)
            event_id, is_new = _store_event(inbox, receipts, event)
            if is_new:
                stored_new = True
            acks.append({"event_id": event_id})
    finally:
        if stored_new:
            _fsync_dir(receipts)
            _fsync_dir(inbox)
        if on_ack is not None:
            for ack in acks:
                on_ack(ack)
    return acks
