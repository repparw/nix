"""Export Grafana configuration privately using its native read/export APIs."""

import argparse
import concurrent.futures
import contextlib
import hashlib
import http.client
import json
import os
import ssl
import tarfile
import tempfile
import threading
import time
import urllib.error
import urllib.parse
from datetime import UTC, datetime
from pathlib import Path

STALE_ERRORS = (
    http.client.RemoteDisconnected,
    http.client.BadStatusLine,
    BrokenPipeError,
    ConnectionResetError,
)
RETRYABLE_STATUSES = {429, 503}

STATIC_ENDPOINTS = {
    "alert-rules.json": "/api/v1/provisioning/alert-rules/export?format=json",
    "alert-rules-api.json": "/api/v1/provisioning/alert-rules",
    "contact-points.json": "/api/v1/provisioning/contact-points/export?format=json&decrypt=true",
    "notification-policies.json": "/api/v1/provisioning/policies/export?format=json",
    "notification-policies-api.json": "/api/v1/provisioning/policies",
    "mute-timings.json": "/api/v1/provisioning/mute-timings/export?format=json",
    "mute-timings-api.json": "/api/v1/provisioning/mute-timings",
    "templates.json": "/api/v1/provisioning/templates",
    "datasources.json": "/api/datasources",
}


class GrafanaClient:
    """Thread-local keep-alive HTTPS client for Grafana API reads."""

    def __init__(self, origin, token, *, timeout=30, connection_factory=None):
        parsed = urllib.parse.urlsplit(origin)
        self._origin = origin
        self._headers = {
            "Authorization": "Bearer " + token,
            "Accept": "application/json",
            "Connection": "keep-alive",
        }
        if connection_factory is None:
            context = ssl.create_default_context()

            def connection_factory():
                return http.client.HTTPSConnection(
                    parsed.hostname, parsed.port, timeout=timeout, context=context
                )

        self._connect = connection_factory
        self._local = threading.local()
        self._lock = threading.Lock()
        self._conns = set()

    def _reset(self):
        conn = getattr(self._local, "conn", None)
        if conn is not None:
            self._local.conn = None
            with self._lock:
                self._conns.discard(conn)
            with contextlib.suppress(OSError):
                conn.close()

    def close(self):
        with self._lock:
            conns, self._conns = list(self._conns), set()
        self._local.conn = None
        for conn in conns:
            with contextlib.suppress(OSError):
                conn.close()

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()

    def fetch(self, endpoint):
        for attempt in range(2):
            conn = getattr(self._local, "conn", None)
            if conn is None:
                conn = self._connect()
                self._local.conn = conn
                with self._lock:
                    self._conns.add(conn)
            try:
                conn.request("GET", endpoint, headers=self._headers)
                resp = conn.getresponse()
                body = resp.read()
            except STALE_ERRORS:
                self._reset()
                if attempt == 0:
                    continue
                raise
            except Exception:
                self._reset()
                raise

            if 300 <= resp.status < 400:
                self._reset()
                raise RuntimeError("Grafana backup refused an HTTP redirect")
            if not 200 <= resp.status < 300:
                self._reset()
                raise urllib.error.HTTPError(
                    self._origin + endpoint,
                    resp.status,
                    resp.reason,
                    resp.headers,
                    None,
                )
            if resp.will_close:
                self._reset()
            return json.loads(body)

    __call__ = fetch


def export(fetch_once, destination, max_workers=8):
    retries_lock = threading.Lock()
    retries_left = 6  # Shared across all reads on Grafana Cloud 503/429 responses.

    def fetch(endpoint):
        nonlocal retries_left
        while True:
            try:
                return fetch_once(endpoint)
            except urllib.error.HTTPError as error:
                error.close()
                try:
                    delay = int((error.headers or {}).get("Retry-After", "10"))
                except ValueError:
                    delay = -1
                if error.code in RETRYABLE_STATUSES and 0 <= delay <= 30:
                    with retries_lock:
                        can_retry = retries_left > 0
                        if can_retry:
                            retries_left -= 1
                    if can_retry:
                        time.sleep(max(1, delay))
                        continue
                path = urllib.parse.urlsplit(endpoint).path
                raise RuntimeError(
                    f"Grafana backup GET {path} returned HTTP {error.code}"
                ) from None

    os.umask(0o077)
    destination = Path(destination)
    destination.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".export-", dir=destination) as temp:
        root = Path(temp)
        files = {}

        def save(name, data):
            content = (json.dumps(data, indent=2, sort_keys=True) + "\n").encode()
            (root / name).write_bytes(content)
            files[name] = hashlib.sha256(content).hexdigest()

        executor = concurrent.futures.ThreadPoolExecutor(max_workers=max_workers)
        try:
            folders = executor.submit(fetch, "/api/folders?limit=1000").result()
            if len(folders) >= 1000:
                raise RuntimeError("Folder listing exceeds backup page limit")
            save("folders.json", folders)

            dashboard_uids = []
            page = 1
            while True:
                items = executor.submit(
                    fetch, f"/api/search?type=dash-db&limit=1000&page={page}"
                ).result()
                if not items:
                    break
                dashboard_uids.extend(
                    urllib.parse.quote(item["uid"], safe="") for item in items
                )
                page += 1

            endpoints = dict(STATIC_ENDPOINTS)
            for folder in folders:
                uid = urllib.parse.quote(folder["uid"], safe="")
                endpoints[f"folder-{uid}-permissions.json"] = (
                    f"/api/folders/{uid}/permissions"
                )
            for uid in dashboard_uids:
                endpoints[f"dashboard-{uid}.json"] = f"/api/dashboards/uid/{uid}"
                endpoints[f"dashboard-{uid}-permissions.json"] = (
                    f"/api/dashboards/uid/{uid}/permissions"
                )

            futures = {
                executor.submit(fetch, endpoint): name
                for name, endpoint in endpoints.items()
            }
            for future in concurrent.futures.as_completed(futures):
                save(futures[future], future.result())
        finally:
            executor.shutdown(wait=True, cancel_futures=True)
        dashboards = len(dashboard_uids)

        save(
            "manifest.json",
            {
                "createdAt": datetime.now(UTC).isoformat(),
                "dashboards": dashboards,
                "files": dict(files),
                "consistency": "Concurrent API reads, not an atomic Cloud snapshot",
                "secrets": "Contact-point secrets included; datasource secrets require separate recovery",
            },
        )
        archive = root / "grafana-cloud-state.tar.gz"
        with tarfile.open(archive, "w:gz") as handle:
            for name in sorted(files):
                handle.add(root / name, arcname=name)
        with tarfile.open(archive, "r:gz") as handle:
            for name, expected_hash in files.items():
                content = handle.extractfile(name).read()
                if hashlib.sha256(content).hexdigest() != expected_hash:
                    raise RuntimeError("Grafana backup archive verification failed")
        os.replace(archive, destination / archive.name)
    return dashboards


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url", required=True)
    parser.add_argument("--token-file", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    origin = args.url.rstrip("/")
    parsed = urllib.parse.urlsplit(origin)
    if parsed.scheme != "https" or parsed.username or parsed.password or parsed.path:
        parser.error("--url must be an HTTPS origin without credentials")
    token = args.token_file.read_text().strip()
    with GrafanaClient(origin, token) as client:
        count = export(client, args.output)
    print(f"Verified Grafana configuration backup: {count} dashboards")


if __name__ == "__main__":
    main()
