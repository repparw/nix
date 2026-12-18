import http.client
import http.server
import importlib.util
import json
import ssl
import stat
import sys
import tarfile
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import Mock, patch
from urllib.error import HTTPError

spec = importlib.util.spec_from_file_location("backup", sys.argv.pop(1))
backup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(backup)


class CountingHTTPServer(http.server.ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, server_address, RequestHandlerClass):
        self.tcp_connections = 0
        self.request_count = 0
        self.counter_lock = threading.Lock()
        super().__init__(server_address, RequestHandlerClass)

    def get_request(self):
        conn, addr = super().get_request()
        with self.counter_lock:
            self.tcp_connections += 1
        return conn, addr


def start_mock_server(handler_cls):
    server = CountingHTTPServer(("127.0.0.1", 0), handler_cls)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server


def http_connection_factory(host, port, timeout):
    return http.client.HTTPConnection(host, port, timeout=timeout)


class BackupTests(unittest.TestCase):
    def test_private_complete_export_and_failed_refresh_preserves_previous(self):
        requested = []

        def fetch(endpoint):
            requested.append(endpoint)
            if endpoint == "/api/folders?limit=1000":
                return [{"uid": "folder"}]
            if endpoint.startswith("/api/search?"):
                return [{"uid": "fleet"}] if endpoint.endswith("page=1") else []
            return {"fixture": endpoint}

        with tempfile.TemporaryDirectory() as root:
            destination = Path(root) / "state"
            self.assertEqual(backup.export(fetch, destination), 1)
            archive = destination / "grafana-cloud-state.tar.gz"
            self.assertEqual(stat.S_IMODE(archive.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(destination.stat().st_mode), 0o700)
            with tarfile.open(archive) as handle:
                manifest = json.load(handle.extractfile("manifest.json"))
                self.assertEqual(manifest["dashboards"], 1)
                self.assertIn("dashboard-fleet-permissions.json", manifest["files"])
                self.assertIn("folder-folder-permissions.json", manifest["files"])
                self.assertIn(
                    "decrypt=true",
                    json.load(handle.extractfile("contact-points.json"))["fixture"],
                )
            previous = archive.read_bytes()

            def failing_fetch(endpoint):
                if endpoint == "/api/v1/provisioning/templates":
                    raise RuntimeError("Cloud unavailable")
                return fetch(endpoint)

            with self.assertRaisesRegex(RuntimeError, "Cloud unavailable"):
                backup.export(failing_fetch, destination)
            self.assertEqual(archive.read_bytes(), previous)
            self.assertEqual(list(destination.iterdir()), [archive])
            self.assertIn("/api/search?type=dash-db&limit=1000&page=2", requested)

    @patch("time.sleep")
    def test_loading_retries_are_shared_across_reads(self, sleep):
        def loading():
            return HTTPError(
                "https://fixture", 503, "Loading", {"Retry-After": "12"}, None
            )

        responses = [loading(), [], *(loading() for _ in range(6))]
        with (
            tempfile.TemporaryDirectory() as root,
            self.assertRaisesRegex(RuntimeError, "HTTP 503"),
        ):
            backup.export(Mock(side_effect=responses), root, max_workers=1)
        self.assertEqual(sleep.call_count, 6)
        sleep.assert_called_with(12)

    @patch("time.sleep")
    def test_concurrent_loading_retries_are_shared_across_workers(self, sleep):
        def always_loading(_endpoint):
            raise HTTPError(
                "https://fixture", 503, "Loading", {"Retry-After": "5"}, None
            )

        with (
            tempfile.TemporaryDirectory() as root,
            self.assertRaisesRegex(RuntimeError, "HTTP 503"),
        ):
            backup.export(always_loading, root, max_workers=8)
        self.assertEqual(sleep.call_count, 6)
        sleep.assert_called_with(5)

    @patch("time.sleep")
    def test_rate_limit_429_retries_recover_and_share_budget(self, sleep):
        attempts = {}
        attempts_lock = threading.Lock()

        def flaky_fetch(endpoint):
            with attempts_lock:
                count = attempts.get(endpoint, 0)
                attempts[endpoint] = count + 1
            if (
                endpoint
                in (
                    "/api/datasources",
                    "/api/dashboards/uid/dash-1",
                )
                and count < 2
            ):
                raise HTTPError(
                    "https://fixture",
                    429,
                    "Too Many Requests",
                    {"Retry-After": "3"},
                    None,
                )
            if endpoint == "/api/folders?limit=1000" and count == 0:
                raise HTTPError(
                    "https://fixture", 503, "Loading", {"Retry-After": "2"}, None
                )
            if endpoint == "/api/folders?limit=1000":
                return [{"uid": "folder-0"}]
            if endpoint == "/api/search?type=dash-db&limit=1000&page=1":
                return [{"uid": "dash-0"}, {"uid": "dash-1"}]
            if endpoint.startswith("/api/search?"):
                return []
            return {"endpoint": endpoint}

        with tempfile.TemporaryDirectory() as root:
            self.assertEqual(backup.export(flaky_fetch, root, max_workers=8), 2)
        self.assertEqual(sleep.call_count, 5)
        self.assertEqual(
            sorted(call.args[0] for call in sleep.call_args_list), [2, 3, 3, 3, 3]
        )

    @patch("time.sleep")
    def test_rate_limit_429_exhaustion_and_invalid_retry_after(self, sleep):
        def always_rate_limited(_endpoint):
            raise HTTPError(
                "https://fixture", 429, "Too Many Requests", {"Retry-After": "4"}, None
            )

        with (
            tempfile.TemporaryDirectory() as root,
            self.assertRaisesRegex(RuntimeError, "HTTP 429"),
        ):
            backup.export(always_rate_limited, root, max_workers=8)
        self.assertEqual(sleep.call_count, 6)
        sleep.assert_called_with(4)

        sleep.reset_mock()

        def excessive_retry_after(_endpoint):
            raise HTTPError(
                "https://fixture", 429, "Too Many Requests", {"Retry-After": "60"}, None
            )

        with (
            tempfile.TemporaryDirectory() as root,
            self.assertRaisesRegex(RuntimeError, "HTTP 429"),
        ):
            backup.export(excessive_retry_after, root, max_workers=4)
        self.assertEqual(sleep.call_count, 0)

        def missing_headers_429(_endpoint):
            raise HTTPError("https://fixture", 429, "Too Many Requests", None, None)

        with (
            tempfile.TemporaryDirectory() as root,
            self.assertRaisesRegex(RuntimeError, "HTTP 429"),
        ):
            backup.export(missing_headers_429, root, max_workers=1)
        self.assertEqual(sleep.call_count, 6)
        sleep.assert_called_with(10)

    def test_concurrent_fetches_and_deterministic_archive_hashes(self):
        active = 0
        peak_active = 0
        lock = threading.Lock()
        barrier = threading.Barrier(4, timeout=2)
        serial_requests = []
        parallel_requests = []

        def fetch(endpoint, *, recorded, use_barrier=False):
            nonlocal active, peak_active
            with lock:
                recorded.append(endpoint)
                active += 1
                peak_active = max(peak_active, active)
            try:
                if use_barrier and endpoint in (
                    "/api/v1/provisioning/alert-rules",
                    "/api/v1/provisioning/policies",
                    "/api/v1/provisioning/mute-timings",
                    "/api/datasources",
                ):
                    barrier.wait()
                if endpoint == "/api/folders?limit=1000":
                    return [{"uid": f"folder-{i}"} for i in range(4)]
                if endpoint == "/api/search?type=dash-db&limit=1000&page=1":
                    return [{"uid": f"dash-{i}"} for i in range(6)]
                if endpoint.startswith("/api/search?"):
                    return []
                return {"endpoint": endpoint}
            finally:
                with lock:
                    active -= 1

        with tempfile.TemporaryDirectory() as root:
            serial_dir = Path(root) / "serial"
            parallel_dir = Path(root) / "parallel"
            self.assertEqual(
                backup.export(
                    lambda ep: fetch(ep, recorded=serial_requests),
                    serial_dir,
                    max_workers=1,
                ),
                6,
            )
            self.assertEqual(
                backup.export(
                    lambda ep: fetch(ep, recorded=parallel_requests, use_barrier=True),
                    parallel_dir,
                    max_workers=8,
                ),
                6,
            )
            self.assertGreaterEqual(peak_active, 4)
            self.assertEqual(len(serial_requests), len(parallel_requests))
            self.assertEqual(sorted(serial_requests), sorted(parallel_requests))

            with (
                tarfile.open(serial_dir / "grafana-cloud-state.tar.gz") as serial_tar,
                tarfile.open(
                    parallel_dir / "grafana-cloud-state.tar.gz"
                ) as parallel_tar,
            ):
                self.assertEqual(serial_tar.getnames(), parallel_tar.getnames())
                for name in serial_tar.getnames():
                    if name == "manifest.json":
                        continue
                    self.assertEqual(
                        serial_tar.extractfile(name).read(),
                        parallel_tar.extractfile(name).read(),
                    )
                serial_manifest = json.load(serial_tar.extractfile("manifest.json"))
                parallel_manifest = json.load(parallel_tar.extractfile("manifest.json"))
                self.assertEqual(serial_manifest["files"], parallel_manifest["files"])
                self.assertEqual(serial_manifest["dashboards"], 6)
                self.assertEqual(parallel_manifest["dashboards"], 6)

    def test_failure_cancels_pending_futures_and_preserves_previous(self):
        def baseline_fetch(endpoint):
            if endpoint == "/api/folders?limit=1000":
                return []
            if endpoint.startswith("/api/search?"):
                return []
            return {"ok": endpoint}

        started_dashboards = []
        started_lock = threading.Lock()
        release_blocker = threading.Event()

        def failing_fetch(endpoint):
            if endpoint == "/api/folders?limit=1000":
                return []
            if endpoint == "/api/search?type=dash-db&limit=1000&page=1":
                return [{"uid": f"dash-{i}"} for i in range(20)]
            if endpoint.startswith("/api/search?"):
                return []
            if endpoint == "/api/dashboards/uid/dash-0":
                raise RuntimeError("Dashboard read failed")
            if endpoint.startswith("/api/dashboards/uid/"):
                with started_lock:
                    started_dashboards.append(endpoint)
                release_blocker.wait(timeout=0.05)
            return {"ok": endpoint}

        with tempfile.TemporaryDirectory() as root:
            destination = Path(root) / "state"
            backup.export(baseline_fetch, destination, max_workers=2)
            archive = destination / "grafana-cloud-state.tar.gz"
            previous = archive.read_bytes()

            with self.assertRaisesRegex(RuntimeError, "Dashboard read failed"):
                backup.export(failing_fetch, destination, max_workers=2)
            release_blocker.set()

            self.assertEqual(archive.read_bytes(), previous)
            self.assertEqual(list(destination.iterdir()), [archive])
            self.assertLess(len(started_dashboards), 39)

    def test_redirect_cannot_forward_backup_credentials(self):
        redirect_targets = []

        class RedirectHandler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format, *args):
                pass

            def do_GET(self):
                if self.path == "/redirected":
                    redirect_targets.append(self.headers.get("Authorization"))
                    body = b"{}"
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                body = b""
                self.send_response(302)
                self.send_header("Location", "/redirected")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()

        server = start_mock_server(RedirectHandler)
        try:
            origin = f"http://127.0.0.1:{server.server_address[1]}"
            with backup.GrafanaClient(
                origin, "secret-token", connection_factory=http_connection_factory
            ) as client:
                with self.assertRaisesRegex(RuntimeError, "redirect"):
                    client.fetch("/api/datasources")
                self.assertEqual(len(client._connections), 0)
            self.assertEqual(redirect_targets, [])
        finally:
            server.shutdown()
            server.server_close()

    def test_keep_alive_reuse_and_stale_connection_retry(self):
        drop_once = {"done": False}
        drop_lock = threading.Lock()
        seen_auth = []

        class KeepAliveHandler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format, *args):
                pass

            def do_GET(self):
                with self.server.counter_lock:
                    self.server.request_count += 1
                seen_auth.append(self.headers.get("Authorization"))
                if self.path == "/drop-once":
                    with drop_lock:
                        should_drop = not drop_once["done"]
                        drop_once["done"] = True
                    if should_drop:
                        self.close_connection = True
                        return
                if self.path == "/close-me":
                    body = json.dumps({"closed": True}).encode()
                    self.send_response(200)
                    self.send_header("Connection", "close")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    self.close_connection = True
                    return
                if self.path == "/error":
                    body = b'{"message":"nope"}'
                    self.send_response(500)
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                body = json.dumps({"path": self.path}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        server = start_mock_server(KeepAliveHandler)
        try:
            origin = f"http://127.0.0.1:{server.server_address[1]}"
            with backup.GrafanaClient(
                origin, "secret-token", connection_factory=http_connection_factory
            ) as client:
                # 4 requests should reuse the exact same TCP connection.
                for i in range(4):
                    self.assertEqual(client.fetch(f"/ok/{i}"), {"path": f"/ok/{i}"})
                self.assertEqual(server.tcp_connections, 1)

                # Server drops the keep-alive connection mid-request once; client retries once.
                self.assertEqual(client.fetch("/drop-once"), {"path": "/drop-once"})
                self.assertEqual(server.tcp_connections, 2)

                # Connection: close closes thread connection so next request opens a fresh one.
                self.assertEqual(client.fetch("/close-me"), {"closed": True})
                self.assertEqual(len(client._connections), 0)
                self.assertEqual(
                    client.fetch("/ok/after-close"), {"path": "/ok/after-close"}
                )
                self.assertEqual(server.tcp_connections, 3)

                # Non-2xx response drains and closes thread connection before raising HTTPError.
                with self.assertRaises(HTTPError) as ctx:
                    client.fetch("/error")
                self.assertEqual(ctx.exception.code, 500)
                self.assertEqual(len(client._connections), 0)
            self.assertTrue(all(auth == "Bearer secret-token" for auth in seen_auth))
        finally:
            server.shutdown()
            server.server_close()

    def test_default_client_uses_https_with_default_ssl_context(self):
        client = backup.GrafanaClient("https://grafana.example.test", "token")
        try:
            conn = client._get_connection()
            self.assertIsInstance(conn, http.client.HTTPSConnection)
            self.assertEqual(conn.host, "grafana.example.test")
            self.assertEqual(conn.port, 443)
            self.assertEqual(conn.timeout, 30)
            self.assertIsInstance(client._ssl_context, ssl.SSLContext)
        finally:
            client.close()
        self.assertEqual(len(client._connections), 0)

    def test_bounded_concurrency_is_faster_than_serial(self):
        latency_s = 0.015
        dashboards = 12

        class SlowMockHandler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format, *args):
                pass

            def do_GET(self):
                time.sleep(latency_s)
                if self.path == "/api/folders?limit=1000":
                    payload = [{"uid": "f1"}, {"uid": "f2"}]
                elif self.path == "/api/search?type=dash-db&limit=1000&page=1":
                    payload = [{"uid": f"d{i}"} for i in range(dashboards)]
                elif self.path.startswith("/api/search?"):
                    payload = []
                else:
                    payload = {"endpoint": self.path}
                body = json.dumps(payload).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        server = start_mock_server(SlowMockHandler)
        try:
            origin = f"http://127.0.0.1:{server.server_address[1]}"
            with tempfile.TemporaryDirectory() as root:
                with backup.GrafanaClient(
                    origin, "token", connection_factory=http_connection_factory
                ) as serial_client:
                    t0 = time.perf_counter()
                    self.assertEqual(
                        backup.export(
                            serial_client, Path(root) / "serial", max_workers=1
                        ),
                        dashboards,
                    )
                    serial_elapsed = time.perf_counter() - t0
                serial_conns = server.tcp_connections

                with backup.GrafanaClient(
                    origin, "token", connection_factory=http_connection_factory
                ) as parallel_client:
                    t1 = time.perf_counter()
                    self.assertEqual(
                        backup.export(
                            parallel_client, Path(root) / "parallel", max_workers=8
                        ),
                        dashboards,
                    )
                    parallel_elapsed = time.perf_counter() - t1
                parallel_conns = server.tcp_connections - serial_conns

            self.assertEqual(serial_conns, 1)
            self.assertLessEqual(parallel_conns, 8)
            self.assertLess(parallel_elapsed, serial_elapsed * 0.45)
        finally:
            server.shutdown()
            server.server_close()


if __name__ == "__main__":
    unittest.main()
