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

            def do_POST(handler):
                key = (
                    handler.path,
                    handler.headers.get("Type"),
                    handler.headers.get("Beta"),
                )
                self.requests.append(key)
                handler.send_response(200 if key in self.pages else 400)
                handler.end_headers()
                handler.wfile.write(self.pages.get(key, "").encode())

            def log_message(self, *_):
                pass

        server = ThreadingHTTPServer(("127.0.0.1", 0), Fixture)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{server.server_port}"
        self.firmware = {
            "slug": "8bitdo-ultimate-2c-firmware",
            "enabled": False,
        }
        self.release = {
            "slug": "nixos-latest-release-notes",
            "enabled": False,
        }

    def run_service(self, *extra, success=True):
        (self.state / "change-watchers.json").write_text(
            json.dumps([self.firmware, self.release, *extra])
        )
        # urlwatch orders cached versions by whole seconds.
        if (self.state / "cache.db").exists():
            time.sleep(1.02 - time.time() % 1)
        result = subprocess.run(
            ["urlwatch-automations", self.state, self.discord],
            cwd=self.state,
            env={"PATH": os.environ["PATH"], "HOME": str(self.state)},
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(result.returncode == 0, success, result.stderr)
        log = self.state / "calls"
        return (
            [json.loads(line) for line in log.read_text().splitlines()]
            if log.exists()
            else []
        )

    def test_replace_disable_and_retry_across_restarts(self):
        self.firmware = {
            "slug": self.firmware["slug"],
            "label": "Fixture",
            "url": self.url + "/version",
            "mode": "regex",
            "pattern": "version: (.*)",
        }
        self.pages["/version"] = "Version: 1"
        self.assertEqual(self.run_service(), [])
        self.assertEqual(self.requests, ["/version"])
        (self.state / "fail").touch()
        self.pages["/version"] = "Version: 2 @everyone " + "x" * 2300
        (first,) = self.run_service(success=False)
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
            "slug": "other",
            "url": self.url + "/other",
            "mode": "regex",
            "patterns": ["missing: (.*)", "build: (.*)"],
            "fetcher": "curl",
        }
        self.pages["/other"] = "build: 1"
        self.assertEqual(self.run_service(extra), [])
        self.assertEqual(self.requests, ["/other"])
        self.assertEqual(self.run_service(extra, extra, success=False), [])
        self.pages["/other"] = "build: 2"
        (report,) = self.run_service(extra)
        self.assertIn("CHANGED: other", report)
        self.assertIn("+2", report)

    def test_malformed_pages_report_on_third_failure_and_preserve_baselines(self):
        self.firmware.update(
            enabled=True,
            mode="extractor",
            extractor="eightBitdoUltimate2cFirmware",
            url=self.url + "/firmware",
        )
        self.release.update(
            enabled=True,
            mode="extractor",
            extractor="nixosReleaseChanges",
            url=self.url + "/release",
        )

        def response(device, version):
            entry = {"type": device, "beta": "", "version": version}
            return json.dumps({"msgState": 1, "error": "", "list": [entry]})

        controller = ("/firmware", "75", "0")
        receiver = ("/firmware", "76", "0")
        valid = {
            controller: response(75, 1.090000033378601),
            receiver: response(76, 1.0299999713897705),
            "/release": test_extractors.NixosReleaseTest.BODY,
        }
        self.pages.update(valid)
        self.assertEqual(self.run_service(), [])
        self.assertCountEqual(self.requests, valid)
        self.pages[controller] = "broken"
        self.pages[receiver] = response(76, 1.03)
        self.pages["/release"] = valid["/release"].split("Nested item")[0]
        self.assertEqual(self.run_service(), [])
        self.pages[receiver] = response(76, 1.04)
        (change,) = self.run_service()
        self.assertIn("CHANGED: " + self.firmware["slug"] + " (receiver", change)
        self.assertIn("+v1.04", change)
        self.assertNotIn("controller", change)
        _, error = self.run_service()
        self.assertIn("ERROR: " + self.firmware["slug"] + " (controller", error)
        self.assertIn("ERROR: " + self.release["slug"], error)
        self.assertNotIn("CHANGED:", error)
        self.pages[controller] = valid[controller]
        self.pages["/release"] = valid["/release"]
        self.assertEqual(self.run_service(), [change, error])
        self.pages[controller] = response(75, 1.1)
        _, _, report = self.run_service()
        self.assertIn("-v1.09", report)
        self.assertIn("+v1.10", report)
        self.assertNotIn("receiver", report)


if __name__ == "__main__":
    unittest.main()
