"""Authenticated Grafana alert HTTP receiver for Hermes triage. No host actions."""

import argparse
import asyncio
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import time

from aiohttp import web

HOSTS = {"alpha", "epsilon", "pi"}
MAX_BODY = 65536
MAX_EVENTS = 1024


class QueueFullError(Exception):
    """Transient backpressure: Grafana should retry instead of dropping events."""


def compact(value, limit):
    if not isinstance(value, str):
        return ""
    return "".join(c for c in value[:limit] if ord(c) >= 32 or c == "\n")


def normalize(payload, now=None):
    now = int(time.time() if now is None else now)
    if not isinstance(payload, dict) or not isinstance(payload.get("alerts"), list):
        raise ValueError("invalid Grafana payload")
    if len(payload["alerts"]) > 64:
        raise ValueError("too many alerts")
    events = []
    for item in payload["alerts"]:
        if not isinstance(item, dict) or not isinstance(item.get("labels"), dict):
            continue
        labels = item["labels"]
        host = labels.get("host")
        opted_in = (
            labels.get("agent_triage") in ("true", "1")
            or labels.get("hermes_triage") == "actionable-v1"
        )
        explicit_service = compact(labels.get("service"), 80)
        # The staged fleet_failed_unit alert uses "name" for systemd units.
        service = explicit_service or (
            compact(labels.get("name"), 80) if opted_in else ""
        )
        critical = labels.get("severity") == "critical" and explicit_service
        if host not in HOSTS or not (opted_in or critical):
            continue
        if service and not re.fullmatch(r"[\w.@:-]{1,80}", service, re.ASCII):
            continue
        fingerprint, starts = item.get("fingerprint"), item.get("startsAt")
        if (
            not isinstance(fingerprint, str)
            or not re.fullmatch(r"[a-fA-F0-9]{8,64}", fingerprint)
            or not isinstance(starts, str)
            or not 10 <= len(starts) <= 64
        ):
            continue
        status = item.get("status", payload.get("status"))
        if status not in ("firing", "resolved"):
            continue
        alertname = compact(labels.get("alertname"), 100)
        if not alertname:
            continue
        annotations = (
            item.get("annotations") if isinstance(item.get("annotations"), dict) else {}
        )
        url = item.get("generatorURL", "")
        if not isinstance(url, str) or not url.startswith(
            "https://repparw.grafana.net/"
        ):
            url = ""
        identity = hashlib.sha256(
            (fingerprint.lower() + "\0" + starts).encode()
        ).hexdigest()
        events.append(
            {
                "id": identity,
                "status": status,
                "host": host,
                "service": service,
                "alertname": alertname,
                "starts_at": starts,
                "received_at": now,
                "severity": compact(labels.get("severity"), 20),
                "summary": compact(annotations.get("summary"), 400),
                "description": compact(annotations.get("description"), 800),
                "grafana_url": url[:512],
            }
        )
    return events


def private_dir(path):
    path.mkdir(parents=True, exist_ok=True, mode=0o700)
    if path.is_symlink() or not path.is_dir():
        raise ValueError("unsafe state directory")
    os.chmod(path, 0o700)


def atomic_write(path, payload):
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=".staged-")
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(json.dumps(payload, sort_keys=True).encode())
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(tmp, path)
        directory_fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(directory_fd)
        finally:
            os.close(directory_fd)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def ingest(state, payload, now=None):
    events = normalize(payload, now)
    if not events:
        return 0
    inbox = state / "events"
    private_dir(inbox)
    existing = {path.stem for path in inbox.glob("*.json")}
    incoming = {event["id"] for event in events}
    if len(existing | incoming) > MAX_EVENTS:
        raise QueueFullError("event queue full")
    for event in events:
        path = inbox / (event["id"] + ".json")
        if path.is_symlink():
            raise ValueError("unsafe event path")
        previous = json.loads(path.read_text()) if path.exists() else {}
        if previous.get("status") == "resolved" and event["status"] == "firing":
            continue
        if previous.get("status") != event["status"]:
            atomic_write(path, event)
    return len(events)


def application(state, token_file):
    def reply(status):
        return web.Response(status=status, headers={"Cache-Control": "no-store"})

    async def receive(request):
        if request.raw_path != "/hooks/grafana":
            return reply(404)
        try:
            token = token_file.read_text().strip()
        except OSError:
            return reply(503)
        if len(token) < 32 or not hmac.compare_digest(
            request.headers.get("Authorization", "").encode(),
            f"Bearer {token}".encode(),
        ):
            return reply(401)
        if "Transfer-Encoding" in request.headers:
            return reply(400)
        if request.content_length is None or not 0 < request.content_length <= MAX_BODY:
            return reply(413)
        try:
            async with asyncio.timeout(10):
                body = await request.read()
            ingested = ingest(state, json.loads(body))
        except (QueueFullError, OSError):
            return reply(503)
        except (ValueError, TypeError, KeyError):
            return reply(422)
        print(f"grafana-alert-triage: accepted {ingested} alerts", flush=True)
        return reply(202)

    app = web.Application(
        client_max_size=MAX_BODY, handler_args={"auto_decompress": False}
    )
    app.router.add_post("/hooks/grafana", receive)
    return app


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=("serve",))
    parser.add_argument("--state", type=Path, required=True)
    parser.add_argument("--token-file", type=Path, required=True)
    parser.add_argument("--port", type=int, default=3988)
    args = parser.parse_args()
    os.umask(0o077)
    private_dir(args.state)
    web.run_app(
        application(args.state, args.token_file),
        host="127.0.0.1",
        port=args.port,
        access_log=None,
        print=None,
    )


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError) as error:
        print(f"grafana-alert-triage: {type(error).__name__}", file=sys.stderr)
        sys.exit(1)
