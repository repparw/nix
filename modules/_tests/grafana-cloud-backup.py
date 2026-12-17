import importlib.util
import json
import stat
import sys
import tarfile
import tempfile
import unittest
import urllib.error
from io import BytesIO, StringIO
from pathlib import Path
from unittest.mock import call, patch

spec = importlib.util.spec_from_file_location("backup", sys.argv.pop(1))
backup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(backup)


class BackupTests(unittest.TestCase):
    def run_cli(self, root, respond):
        token = root / "token"
        token.write_text("fixture-secret")
        argv = [
            "backup",
            "--url",
            "https://fixture.grafana.net",
            "--token-file",
            str(token),
            "--output",
            str(root / "state"),
        ]
        with (
            patch.object(sys, "argv", argv),
            patch("urllib.request.OpenerDirector.open", side_effect=respond),
            patch("time.sleep") as sleep,
            patch("sys.stderr", new_callable=StringIO) as stderr,
        ):
            self.sleep = sleep
            self.stderr = stderr
            backup.main()

    def test_loading_retries_only_the_failed_read(self):
        paths = []

        def respond(request, timeout):
            paths.append(request.selector)
            if len(paths) in (2, 3):
                raise urllib.error.HTTPError(
                    request.full_url, 503, "Loading", {"Retry-After": "12"}, None
                )
            return BytesIO(b"[]")

        with tempfile.TemporaryDirectory() as root:
            self.run_cli(Path(root), respond)
            self.assertTrue((Path(root) / "state/grafana-cloud-state.tar.gz").is_file())
        self.assertEqual(self.sleep.call_args_list, [call(12), call(12)])
        self.assertEqual(paths.count(paths[0]), 1)
        self.assertEqual(paths[1:4], ["/api/v1/provisioning/alert-rules"] * 3)

    def test_retry_budget_is_shared_across_endpoints(self):
        def loading():
            return urllib.error.HTTPError(
                "https://fixture.grafana.net/", 503, "Loading", {}, None
            )

        responses = [loading(), BytesIO(b"[]"), *(loading() for _ in range(6))]
        with tempfile.TemporaryDirectory() as root, self.assertRaises(SystemExit):
            self.run_cli(Path(root), responses)
        self.assertEqual(self.sleep.call_args_list, [call(10)] * 6)

    def test_http_failure_is_bounded_and_private(self):
        for status, delay, retries in [
            (503, "10", 6),
            (503, "900", 0),
            (503, "invalid", 0),
            (403, "10", 0),
        ]:
            with (
                self.subTest(status=status, delay=delay),
                tempfile.TemporaryDirectory() as root,
            ):
                error = urllib.error.HTTPError(
                    "https://fixture.grafana.net/",
                    status,
                    "private response",
                    {"Retry-After": delay},
                    BytesIO(b"private response"),
                )
                with self.assertRaises(SystemExit):
                    self.run_cli(Path(root), error)
                self.assertEqual(self.sleep.call_args_list, [call(10)] * retries)
                self.assertTrue(error.closed)
                message = self.stderr.getvalue()
                self.assertIn(
                    f"GET /api/v1/provisioning/alert-rules/export returned HTTP {status}",
                    message,
                )
                for private in ("fixture-secret", "private response", "?format=json"):
                    self.assertNotIn(private, message)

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

    def test_redirect_cannot_forward_backup_credentials(self):
        with self.assertRaisesRegex(RuntimeError, "redirect"):
            backup.NoRedirects().redirect_request(
                None, None, 302, "Found", {}, "https://other.example"
            )


if __name__ == "__main__":
    unittest.main()
