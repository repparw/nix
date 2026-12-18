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

STALE_CONNECTION_ERRORS = (
    http.client.RemoteDisconnected,
    http.client.BadStatusLine,
    BrokenPipeError,
    ConnectionResetError,
)
RETRYABLE_HTTP_CODES = frozenset({429, 503})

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
        self._host = parsed.hostname
        self._port = parsed.port
        self._timeout = timeout
        self._headers = {
            "Authorization": "Bearer " + token,
            "Accept": "application/json",
            "Connection": "keep-alive",
        }
        self._ssl_context = (
            None if connection_factory is not None else ssl.create_default_context()
        )
        self._connection_factory = connection_factory
        self._local = threading.local()
        self._lock = threading.Lock()
        self._connections = set()

    def _create_connection(self):
        if self._connection_factory is not None:
            return self._connection_factory(self._host, self._port, self._timeout)
        return http.client.HTTPSConnection(
            self._host,
            self._port,
            timeout=self._timeout,
            context=self._ssl_context,
        )

    def _get_connection(self):
        conn = getattr(self._local, "conn", None)
        if conn is None:
            conn = self._create_connection()
            self._local.conn = conn
            with self._lock:
                self._connections.add(conn)
        return conn

    def _close_thread_connection(self):
        conn = getattr(self._local, "conn", None)
        if conn is not None:
            self._local.conn = None
            with self._lock:
                self._connections.discard(conn)
            conn.close()

    def close(self):
        with self._lock:
            connections = list(self._connections)
            self._connections.clear()
        self._local.conn = None
        for conn in connections:
            with contextlib.suppress(OSError):
                conn.close()

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()

    def fetch(self, endpoint):
        for attempt in range(2):
            conn = self._get_connection()
            try:
                conn.request("GET", endpoint, headers=self._headers)
                response = conn.getresponse()
            except STALE_CONNECTION_ERRORS:
                self._close_thread_connection()
                if attempt == 0:
                    continue
                raise
            except Exception:
                self._close_thread_connection()
                raise

            try:
                body = response.read()
            except Exception:
                self._close_thread_connection()
                raise

            status = response.status
            connection_tokens = {
                token.strip().lower()
                for token in (response.getheader("Connection") or "").split(",")
            }
            should_close = response.will_close or "close" in connection_tokens

            if 300 <= status < 400:
                self._close_thread_connection()
                raise RuntimeError("Grafana backup refused an HTTP redirect")
            if status < 200 or status >= 300:
                self._close_thread_connection()
                raise urllib.error.HTTPError(
                    self._origin + endpoint,
                    status,
                    response.reason,
                    response.headers,
                    None,
                )
            if should_close:
                self._close_thread_connection()
            return json.loads(body)

    __call__ = fetch


def export(fetch_once, destination, max_workers=8):
    if max_workers < 1:
        raise ValueError("max_workers must be at least 1")

    retries_lock = threading.Lock()
    retries_left = 6  # Shared across all reads on Grafana Cloud 503/429 responses.
    abort = threading.Event()
    error_lock = threading.Lock()
    first_error = None
    pending_lock = threading.Lock()
    pending = set()

    def record_failure(exc):
        nonlocal first_error
        with error_lock:
            if first_error is None:
                first_error = exc
        abort.set()
        with pending_lock:
            futures = list(pending)
        for future in futures:
            future.cancel()

    def fetch(endpoint):
        nonlocal retries_left
        while not abort.is_set():
            try:
                return fetch_once(endpoint)
            except urllib.error.HTTPError as error:
                error.close()
                headers = error.headers or {}
                try:
                    delay = int(headers.get("Retry-After", "10"))
                except ValueError:
                    delay = -1
                if error.code not in RETRYABLE_HTTP_CODES or not 0 <= delay <= 30:
                    path = urllib.parse.urlsplit(endpoint).path
                    exc = RuntimeError(
                        f"Grafana backup GET {path} returned HTTP {error.code}"
                    )
                    record_failure(exc)
                    raise exc from None
                with retries_lock:
                    if not retries_left:
                        path = urllib.parse.urlsplit(endpoint).path
                        exc = RuntimeError(
                            f"Grafana backup GET {path} returned HTTP {error.code}"
                        )
                        record_failure(exc)
                        raise exc from None
                    retries_left -= 1
                time.sleep(max(1, delay))
            except BaseException as exc:
                record_failure(exc)
                raise
        return None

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

        def submit(fn, *args):
            with pending_lock:
                future = executor.submit(fn, *args)
                pending.add(future)
            return future

        def await_result(future):
            try:
                result = future.result()
            except concurrent.futures.CancelledError:
                with error_lock:
                    if first_error is not None:
                        raise first_error from None
                raise
            with error_lock:
                if first_error is not None:
                    raise first_error
            return result

        try:
            folders_future = submit(fetch, "/api/folders?limit=1000")
            static_futures = [
                (name, submit(fetch, endpoint))
                for name, endpoint in STATIC_ENDPOINTS.items()
            ]

            folders = await_result(folders_future)
            if len(folders) >= 1000:
                raise RuntimeError("Folder listing exceeds backup page limit")
            save("folders.json", folders)

            folder_permission_futures = []
            for folder in folders:
                uid = urllib.parse.quote(folder["uid"], safe="")
                folder_permission_futures.append(
                    (
                        f"folder-{uid}-permissions.json",
                        submit(fetch, f"/api/folders/{uid}/permissions"),
                    )
                )

            dashboard_futures = []
            page = 1
            dashboards = 0
            while True:
                items = await_result(
                    submit(fetch, f"/api/search?type=dash-db&limit=1000&page={page}")
                )
                if not items:
                    break
                for item in items:
                    uid = urllib.parse.quote(item["uid"], safe="")
                    dashboard_futures.append(
                        (
                            f"dashboard-{uid}.json",
                            submit(fetch, f"/api/dashboards/uid/{uid}"),
                        )
                    )
                    dashboard_futures.append(
                        (
                            f"dashboard-{uid}-permissions.json",
                            submit(fetch, f"/api/dashboards/uid/{uid}/permissions"),
                        )
                    )
                    dashboards += 1
                page += 1

            for name, future in (
                static_futures + folder_permission_futures + dashboard_futures
            ):
                save(name, await_result(future))
        except BaseException:
            abort.set()
            with pending_lock:
                futures = list(pending)
            for future in futures:
                future.cancel()
            executor.shutdown(wait=True, cancel_futures=True)
            raise
        else:
            executor.shutdown(wait=True)

        save(
            "manifest.json",
            {
                "createdAt": datetime.now(UTC).isoformat(),
                "dashboards": dashboards,
                "files": dict(files),
                "consistency": "Sequential API reads, not an atomic Cloud snapshot",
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
