"""Exercise the Android import boundary against an isolated ActivityWatch instance."""

from http.client import HTTPConnection
import json
import os
from pathlib import Path
import socket
from subprocess import Popen
import sys
import tempfile
import time

TOKEN = "test-key" * 5
NAME = "aw-watcher-android_phone"
EVENT = {
    "timestamp": "2026-01-01T01:02:03Z",
    "duration": 7.5,
    "data": {"app": "Example", "package": "org.example"},
}
BUCKET = {
    "id": NAME,
    "hostname": "phone",
    "type": "currentwindow",
    "client": "aw-android",
    "events": [EVENT],
}


def send(port, *, key=TOKEN, bucket=BUCKET, path="/api/0/import"):
    payload = json.dumps({"buckets": {bucket["id"]: bucket}})
    client, server = socket.socketpair()
    with client, server:
        with Popen([sys.executable, sys.argv[1], str(port)], stdin=server) as handler:
            server.close()
            client.settimeout(5)
            conn = HTTPConnection("localhost")
            conn.sock = client
            conn.request(
                "POST",
                path,
                payload,
                {"Authorization": "Bearer " + key, "Content-Type": "application/json"},
            )
            response = conn.getresponse()
            response.read()
            assert handler.wait(timeout=5) == 0
            return response.status


def check(root):
    os.environ["HOME"] = os.environ["CREDENTIALS_DIRECTORY"] = str(root)
    (root / "token").write_text(TOKEN)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]

    assert send(port, key="wrong") == 401
    assert send(port, path="/api/0/buckets/") == 404
    assert send(port, bucket=dict(BUCKET, id="aw-watcher-window_alpha")) == 400
    private = dict(EVENT, data=dict(EVENT["data"], url="https://example.org"))
    assert send(port, bucket=dict(BUCKET, events=[private])) == 400
    assert send(port) == 503

    with Popen(
        [
            "aw-server",
            "--host",
            "127.0.0.1",
            "--port",
            str(port),
            "--dbpath",
            str(root / "test.db"),
        ]
    ) as aw:
        try:
            for _ in range(100):
                assert aw.poll() is None
                try:
                    with socket.create_connection(("127.0.0.1", port)):
                        break
                except ConnectionRefusedError:
                    time.sleep(0.05)
            else:
                raise RuntimeError("aw-server did not start")
            assert send(port) == 200
            assert send(port) == 200
            conn = HTTPConnection("127.0.0.1", port, timeout=5)
            try:
                conn.request("GET", f"/api/0/buckets/{NAME}/events")
                events = json.load(conn.getresponse())
            finally:
                conn.close()
            assert len(events) == 1 and events[0]["data"] == EVENT["data"]
        finally:
            aw.terminate()


with tempfile.TemporaryDirectory() as directory:
    check(Path(directory))
