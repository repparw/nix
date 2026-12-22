"""Accept only app-usage batches from Android on a private Tailscale Serve socket."""

from hmac import compare_digest
from http.client import HTTPConnection, HTTPException
from http.server import BaseHTTPRequestHandler
import json
import os
from pathlib import Path
import re
import socket
import sys
from types import SimpleNamespace

MAX_BYTES = 256 * 1024
IMPORT = "/api/0/import"


def phone_batch(payload):
    try:
        ((name, bucket),) = payload["buckets"].items()
        if (
            set(payload) != {"buckets"}
            or not re.fullmatch(r"aw-watcher-android_[a-z0-9_-]+", name)
            or set(bucket) != {"id", "hostname", "client", "type", "events"}
            or bucket["id"] != name
            or bucket["hostname"] != name.removeprefix("aw-watcher-android_")
            or bucket["client"] != "aw-android"
            or bucket["type"] != "currentwindow"
        ):
            return False
        events = bucket["events"]
        return (
            isinstance(events, list)
            and bool(events)
            and all(
                set(event) == {"data", "duration", "timestamp"}
                and set(event["data"]) == {"app", "package"}
                and all(isinstance(value, str) for value in event["data"].values())
                and isinstance(event["timestamp"], str)
                and type(event["duration"]) in (int, float)
                and 0 < event["duration"] <= 900
                for event in events
            )
        )
    except (AttributeError, KeyError, TypeError, ValueError, RecursionError):
        return False


class ImportHandler(BaseHTTPRequestHandler):
    timeout = 10
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 5600

    def log_message(self, *_):
        # Request targets, headers and event bodies are private.
        pass

    def do_POST(self):
        status = self.receive()
        self.send_response(status)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def receive(self):
        if self.path != IMPORT:
            return 404
        auth = self.headers.get_all("Authorization", [])
        if len(auth) != 1 or not compare_digest(auth[0].encode(), self.server.bearer):
            return 401
        if self.headers.get_content_type() != "application/json":
            return 415
        lengths = self.headers.get_all("Content-Length", [])
        if len(lengths) != 1 or "Transfer-Encoding" in self.headers:
            return 400
        if not re.fullmatch("[0-9]{1,6}", lengths[0]) or int(lengths[0]) > MAX_BYTES:
            return 413
        body = self.rfile.read(int(lengths[0]))
        try:
            payload = json.loads(body)
        except (ValueError, RecursionError):
            return 400
        if len(body) != int(lengths[0]) or not phone_batch(payload):
            return 400

        # Re-encode the parsed object to avoid ambiguous duplicate JSON keys.
        conn = HTTPConnection("127.0.0.1", self.port, timeout=8)
        try:
            conn.request(
                "POST",
                IMPORT,
                json.dumps(payload).encode(),
                {"Content-Type": "application/json"},
            )
            response = conn.getresponse()
            return 200 if response.status == 200 and not response.read(1) else 502
        except (OSError, HTTPException):
            return 503
        finally:
            conn.close()


if __name__ == "__main__":
    token = (Path(os.environ["CREDENTIALS_DIRECTORY"]) / "token").read_bytes().strip()
    if len(token) < 32:
        raise SystemExit("Missing or invalid import credential")
    with socket.socket(fileno=0) as connection:
        ImportHandler(
            connection, ("localhost", 0), SimpleNamespace(bearer=b"Bearer " + token)
        )
