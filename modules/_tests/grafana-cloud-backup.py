import http.client
import http.server
import importlib.util
import json
import stat
import sys
import tarfile
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import Mock, patch
from urllib.error import HTTPError

spec = importlib.util.spec_from_file_location("backup", sys.argv.pop(1))
backup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(backup)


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
                self.assertEqual(
                    manifest["consistency"],
                    "Concurrent API reads, not an atomic Cloud snapshot",
                )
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
            backup.export(Mock(side_effect=responses), root)
        self.assertEqual(sleep.call_count, 6)
        sleep.assert_called_with(12)

    @patch("time.sleep")
    def test_rate_limit_retries_and_failure_cancellation(self, sleep):
        attempts = {}
        lock = threading.Lock()

        def flaky(endpoint):
            with lock:
                n = attempts.get(endpoint, 0)
                attempts[endpoint] = n + 1
            if endpoint in ("/api/datasources", "/api/dashboards/uid/d0") and n == 0:
                raise HTTPError(
                    "https://fixture", 429, "Rate Limited", {"Retry-After": "3"}, None
                )
            if endpoint == "/api/folders?limit=1000":
                return []
            if endpoint == "/api/search?type=dash-db&limit=1000&page=1":
                return [{"uid": "d0"}]
            if endpoint.startswith("/api/search?"):
                return []
            return {"endpoint": endpoint}

        with tempfile.TemporaryDirectory() as root:
            self.assertEqual(backup.export(flaky, root, max_workers=4), 1)
        self.assertEqual(sleep.call_count, 2)
        sleep.assert_called_with(3)

        sleep.reset_mock()
        with (
            tempfile.TemporaryDirectory() as root,
            self.assertRaisesRegex(RuntimeError, "HTTP 429"),
        ):
            backup.export(
                Mock(
                    side_effect=HTTPError(
                        "https://fixture",
                        429,
                        "Rate Limited",
                        {"Retry-After": "60"},
                        None,
                    )
                ),
                root,
                max_workers=2,
            )
        self.assertEqual(sleep.call_count, 0)

        started = []
        gate = threading.Event()

        def failing(endpoint):
            if endpoint == "/api/folders?limit=1000":
                return []
            if endpoint == "/api/search?type=dash-db&limit=1000&page=1":
                return [{"uid": f"d{i}"} for i in range(15)]
            if endpoint.startswith("/api/search?"):
                return []
            if endpoint == "/api/dashboards/uid/d0":
                raise RuntimeError("boom")
            with lock:
                started.append(endpoint)
            gate.wait(timeout=0.05)
            return {"ok": endpoint}

        with (
            tempfile.TemporaryDirectory() as root,
            self.assertRaisesRegex(RuntimeError, "boom"),
        ):
            backup.export(failing, root, max_workers=2)
        gate.set()
        self.assertLess(len(started), 29)

    def test_parallel_export_matches_serial_output(self):
        barrier = threading.Barrier(4, timeout=2)
        lock = threading.Lock()
        serial_reqs, parallel_reqs = [], []

        def make_fetch(recorded, use_barrier=False):
            def fetch(endpoint):
                with lock:
                    recorded.append(endpoint)
                if use_barrier and endpoint in (
                    "/api/v1/provisioning/alert-rules",
                    "/api/v1/provisioning/policies",
                    "/api/v1/provisioning/mute-timings",
                    "/api/datasources",
                ):
                    barrier.wait()
                if endpoint == "/api/folders?limit=1000":
                    return [{"uid": "f0"}, {"uid": "f1"}]
                if endpoint == "/api/search?type=dash-db&limit=1000&page=1":
                    return [{"uid": f"d{i}"} for i in range(4)]
                if endpoint.startswith("/api/search?"):
                    return []
                return {"endpoint": endpoint}

            return fetch

        with tempfile.TemporaryDirectory() as root:
            serial_dir, parallel_dir = Path(root) / "serial", Path(root) / "parallel"
            self.assertEqual(
                backup.export(make_fetch(serial_reqs), serial_dir, max_workers=1), 4
            )
            self.assertEqual(
                backup.export(
                    make_fetch(parallel_reqs, use_barrier=True),
                    parallel_dir,
                    max_workers=8,
                ),
                4,
            )
            self.assertEqual(sorted(serial_reqs), sorted(parallel_reqs))
            with (
                tarfile.open(serial_dir / "grafana-cloud-state.tar.gz") as a,
                tarfile.open(parallel_dir / "grafana-cloud-state.tar.gz") as b,
            ):
                self.assertEqual(a.getnames(), b.getnames())
                self.assertEqual(
                    json.load(a.extractfile("manifest.json"))["files"],
                    json.load(b.extractfile("manifest.json"))["files"],
                )

    def test_client_keep_alive_retry_and_redirect_refusal(self):
        conns, redirect_hits, dropped = [0], [], [False]

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def do_GET(self):
                if self.path == "/drop-once" and not dropped[0]:
                    dropped[0] = True
                    self.close_connection = True
                    return
                if self.path == "/redirect":
                    self.send_response(302)
                    self.send_header("Location", "/target")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                if self.path == "/target":
                    redirect_hits.append(self.headers.get("Authorization"))
                status = 500 if self.path == "/error" else 200
                body = json.dumps({"path": self.path}).encode()
                self.send_response(status)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        class Server(http.server.ThreadingHTTPServer):
            allow_reuse_address = True
            daemon_threads = True

            def get_request(self):
                conns[0] += 1
                return super().get_request()

        server = Server(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            port = server.server_address[1]
            with backup.GrafanaClient(
                f"http://127.0.0.1:{port}",
                "secret-token",
                connection_factory=lambda: http.client.HTTPConnection(
                    "127.0.0.1", port, timeout=5
                ),
            ) as client:
                for i in range(3):
                    self.assertEqual(client.fetch(f"/ok/{i}"), {"path": f"/ok/{i}"})
                self.assertEqual(conns[0], 1)

                self.assertEqual(client.fetch("/drop-once"), {"path": "/drop-once"})
                self.assertEqual(conns[0], 2)

                with self.assertRaisesRegex(RuntimeError, "redirect"):
                    client.fetch("/redirect")
                self.assertEqual(redirect_hits, [])
                self.assertEqual(len(client._conns), 0)

                with self.assertRaises(HTTPError) as ctx:
                    client.fetch("/error")
                self.assertEqual(ctx.exception.code, 500)
                self.assertEqual(len(client._conns), 0)
        finally:
            server.shutdown()
            server.server_close()

        with backup.GrafanaClient("https://grafana.example.test", "token") as client:
            conn = client._connect()
            self.assertIsInstance(conn, http.client.HTTPSConnection)
            self.assertEqual(
                (conn.host, conn.port, conn.timeout), ("grafana.example.test", 443, 30)
            )


if __name__ == "__main__":
    unittest.main()
