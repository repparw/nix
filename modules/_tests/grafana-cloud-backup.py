from contextlib import redirect_stderr
import importlib.util
from io import BytesIO, StringIO
import json
from pathlib import Path
import stat
import sys
import tarfile
import tempfile
import unittest
import urllib.error
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("backup", sys.argv.pop(1))
backup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(backup)


class BackupTests(unittest.TestCase):
    def test_cli_reports_http_failure_without_credentials_or_response(self):
        origin = "https://fixture.grafana.net"
        endpoint = "/api/v1/provisioning/alert-rules/export"
        with tempfile.TemporaryDirectory() as root:
            root = Path(root)
            token = root / "token"
            token.write_text("fixture-private-token")
            output = root / "state"
            output.mkdir()
            archive = output / "grafana-cloud-state.tar.gz"
            archive.write_bytes(b"previous archive")
            argv = ["backup", "--url", origin, "--token-file", str(token), "--output", str(output)]
            error = urllib.error.HTTPError(
                origin + endpoint + "?format=json", 503, "private response", {}, BytesIO(b"private response")
            )
            stderr = StringIO()
            with (
                patch.object(sys, "argv", argv),
                patch("urllib.request.OpenerDirector.open", side_effect=error),
                redirect_stderr(stderr),
                self.assertRaises(SystemExit) as exit_status,
            ):
                backup.main()
            self.assertEqual(exit_status.exception.code, 1)
            self.assertEqual(stderr.getvalue(), f"Grafana backup request failed: GET {endpoint} returned HTTP 503\n")
            self.assertEqual(archive.read_bytes(), b"previous archive")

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
                self.assertIn("decrypt=true", json.load(handle.extractfile("contact-points.json"))["fixture"])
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
            backup.NoRedirects().redirect_request(None, None, 302, "Found", {}, "https://other.example")


if __name__ == "__main__":
    unittest.main()
