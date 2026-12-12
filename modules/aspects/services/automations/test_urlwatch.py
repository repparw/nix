"""Exercise the packaged service command against loopback pages and a fake Discord."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import unittest

import test_extractors


class ServiceTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.state = Path(tmp.name)
        self.discord = self.state / "discord"
        self.discord.write_text(
            f"#!{sys.executable}\n"
            "import json, pathlib, sys\n"
            "assert sys.argv[1] == 'post' and len(sys.argv) == 3\n"
            "with open('calls', 'a') as log: print(json.dumps(sys.argv[2]), file=log)\n"
            "sys.exit(int(pathlib.Path('fail').exists()))\n"
        )
        self.discord.chmod(0o700)
        self.pages = {}
        self.requests = []

        class Fixture(BaseHTTPRequestHandler):
            def do_GET(handler):
                self.requests.append(handler.path)
                handler.send_response(200)
                handler.end_headers()
                handler.wfile.write(self.pages[handler.path].encode())

            def log_message(self, *_):
                pass

        server = ThreadingHTTPServer(("127.0.0.1", 0), Fixture)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{server.server_port}"
        self.firmware = {
            "slug": "8bitdo-ultimate-2c-firmware", "enabled": False,
        }
        self.release = {
            "slug": "nixos-latest-release-notes", "enabled": False,
        }
        self.cve = {
            "slug": "cve-now-fleet-critical", "enabled": False,
        }

    def run_service(self, *extra, success=True):
        (self.state / "change-watchers.json").write_text(
            json.dumps([self.firmware, self.release, self.cve, *extra])
        )
        # urlwatch orders cached versions by whole seconds.
        time.sleep(1.01)
        result = subprocess.run(
            ["urlwatch-automations", self.state, self.discord],
            cwd=self.state, env={"PATH": os.environ["PATH"], "HOME": str(self.state)},
            capture_output=True, text=True, timeout=30,
        )
        self.assertEqual(result.returncode == 0, success, result.stderr)
        log = self.state / "calls"
        return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []

    def test_replace_disable_and_retry_across_restarts(self):
        self.firmware = {
            "slug": self.firmware["slug"], "label": "Fixture", "url": self.url + "/version",
            "mode": "regex", "pattern": "version: (.*)",
        }
        self.pages["/version"] = "Version: 1"
        self.assertEqual(self.run_service(), [])
        self.assertEqual(self.requests, ["/version"])
        (self.state / "fail").touch()
        self.pages["/version"] = "Version: 2 @everyone " + "x" * 2300
        first, = self.run_service(success=False)
        self.assertIn("CHANGED: Fixture", first)
        self.assertIn("+2", first)
        self.assertNotIn("@everyone", first)
        self.assertLessEqual(len(first), 2000)
        (self.state / "fail").unlink()
        self.pages["/version"] = "Version: 3"
        calls = self.run_service()
        self.assertEqual(calls[:2], [first, first])
        self.assertEqual(len(calls), 3)
        self.assertIn("CHANGED: Fixture", calls[2])
        self.assertEqual(self.run_service(), calls)

    def test_added_curl_job_and_invalid_overrides(self):
        extra = {
            "slug": "other", "url": self.url + "/other", "mode": "regex",
            "patterns": ["missing: (.*)", "build: (.*)"], "fetcher": "curl",
        }
        self.pages["/other"] = "build: 1"
        self.assertEqual(self.run_service(extra), [])
        self.assertEqual(self.requests, ["/other"])
        self.assertEqual(self.run_service(extra, extra, success=False), [])
        self.pages["/other"] = "build: 2"
        report, = self.run_service(extra)
        self.assertIn("CHANGED: other", report)
        self.assertIn("+2", report)

    def test_cve_now_extractor_reports_new_fleet_matches(self):
        self.cve.update(
            enabled=True,
            label="cve.now: fleet-relevant critical and KEV vulnerabilities",
            url=self.url + "/vulnerabilities",
            fetchUrl=self.url + "/feed",
            mode="extractor",
            extractor="cveNowFleetVulnerabilities",
        )
        feed = json.loads(json.dumps(test_extractors.CveNowTest.FEED))
        self.pages["/feed"] = json.dumps(feed)
        self.assertEqual(self.run_service(), [])
        self.assertEqual(self.requests, ["/feed"])

        feed["items"].insert(
            0,
            {
                "id": "CVE-2026-4000",
                "title": "CVE-2026-4000: Miniflux denial of service",
                "url": "https://cve.now/CVE-2026-4000",
                "content_text": "Miniflux before 2.2.16 is affected.",
            },
        )
        self.pages["/feed"] = json.dumps(feed)
        report, = self.run_service()
        self.assertIn("CHANGED: cve.now", report)
        self.assertIn("+CVE-2026-4000 — Miniflux denial of service", report)
        self.assertNotIn("Cisco", report)
        self.assertNotIn("Anonymizer", report)

    def test_malformed_pages_report_on_third_failure_and_preserve_baselines(self):
        self.firmware.update(enabled=True, mode="extractor", extractor="eightBitdoUltimate2cFirmware",
                             url=self.url + "/firmware")
        self.release.update(enabled=True, mode="extractor", extractor="nixosReleaseChanges",
                            url=self.url + "/release")
        valid = {
            "/firmware": '<div id="ultimate-2c-wireless"><!-- Controller firmware -->'
                         '<h5>Firmware v1</h5><!-- Adapter firmware --><h5>Firmware v2</h5>',
            "/release": test_extractors.NixosReleaseTest.BODY,
        }
        self.pages.update(valid)
        self.assertEqual(self.run_service(), [])
        self.pages["/firmware"] = valid["/firmware"].replace("<h5>Firmware v1</h5>", "")
        self.pages["/release"] = valid["/release"].split("Nested item")[0]
        self.assertEqual(self.run_service(), [])
        self.assertEqual(self.run_service(), [])
        error, = self.run_service()
        for watcher in (self.firmware, self.release):
            self.assertIn("ERROR: " + watcher["slug"], error)
        self.assertNotIn("CHANGED:", error)
        self.pages.update(valid)
        self.assertEqual(self.run_service(), [error])
        self.pages["/firmware"] = valid["/firmware"].replace("v1", "v3")
        _, report = self.run_service()
        self.assertIn("-controller v1, adapter v2", report)
        self.assertIn("+controller v3, adapter v2", report)


if __name__ == "__main__":
    unittest.main()
