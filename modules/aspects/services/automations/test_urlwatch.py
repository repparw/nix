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

import yaml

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
        self.urls = self.state / "urls.yaml"
        self.jobs = list(
            yaml.safe_load_all(Path(os.environ["watcherUrls"]).read_text())
        )
        self.valid = {
            "/firmware": '<div id="ultimate-2c-wireless"><!-- Controller firmware -->'
            "<h5>Firmware v1</h5><!-- Adapter firmware --><h5>Firmware v2</h5>",
            "/release": test_extractors.NixosReleaseTest.BODY,
        }
        self.pages.update(self.valid)
        paths = {
            "https://support.8bitdo.com/#ultimate-2c-wireless": "/firmware",
            "https://nixos.org/manual/nixos/unstable/release-notes": "/release",
        }
        for job in self.jobs:
            location = job.setdefault("user_visible_url", job["url"])
            job["url"] = self.url + paths[location]
        self.urls.write_text(yaml.safe_dump_all(self.jobs))

    def invoke(self, *args, success=True):
        result = subprocess.run(
            ["urlwatch-automations", self.urls, *args],
            cwd=self.state,
            env={"PATH": os.environ["PATH"], "HOME": str(self.state)},
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(result.returncode == 0, success, result.stderr)
        return result

    def run_service(self, success=True):
        # urlwatch orders cached versions by whole seconds.
        time.sleep(1.01)
        self.invoke(self.state, self.discord, success=success)
        log = self.state / "calls"
        return (
            [json.loads(line) for line in log.read_text().splitlines()]
            if log.exists()
            else []
        )

    def test_retry_across_restarts(self):
        self.assertEqual(self.run_service(), [])
        self.assertCountEqual(self.requests, self.valid)
        (self.state / "fail").touch()
        self.pages["/release"] = self.valid["/release"].replace(
            "Nested item", "@everyone " + "x" * 2300
        )
        (first,) = self.run_service(success=False)
        self.assertIn("CHANGED: NixOS latest release notes", first)
        self.assertNotIn("@everyone", first)
        self.assertIn("@\u200b", first)
        self.assertLessEqual(len(first), 2000)
        (self.state / "fail").unlink()
        self.pages["/firmware"] = self.valid["/firmware"].replace("v1", "v3")
        calls = self.run_service()
        self.assertEqual(calls[:2], [first, first])
        self.assertEqual(len(calls), 3)
        self.assertIn("+controller v3, adapter v2", calls[2])
        self.assertEqual(self.run_service(), calls)

    def test_filter_does_not_consume_the_queue_or_advance_the_baseline(self):
        self.assertEqual(self.run_service(), [])
        pending = self.state / "pending-1.txt"
        pending.write_text("held")
        self.pages["/firmware"] = self.valid["/firmware"].replace("v1", "v3")
        url = "https://support.8bitdo.com/#ultimate-2c-wireless"
        self.assertIn("controller v3", self.invoke("--test-filter", url).stdout)
        self.pages["/firmware"] = ""
        self.invoke("--test-filter", url, success=False)
        self.assertEqual(pending.read_text(), "held")
        self.assertFalse((self.state / "calls").exists())
        self.pages["/firmware"] = self.valid["/firmware"].replace("v1", "v3")
        held, report = self.run_service()
        self.assertEqual(held, "held")
        self.assertIn("-controller v1, adapter v2", report)

    def test_duplicate_visible_urls_are_rejected_before_fetching(self):
        self.jobs[1]["user_visible_url"] = self.jobs[0]["user_visible_url"]
        self.urls.write_text(yaml.safe_dump_all(self.jobs))
        (self.state / "pending-1.txt").write_text("held")
        self.assertEqual(self.run_service(success=False), ["held"])
        self.assertEqual(self.requests, [])

    def test_malformed_pages_report_on_third_failure_and_preserve_baselines(self):
        valid = self.valid
        self.assertEqual(self.run_service(), [])
        self.pages["/firmware"] = valid["/firmware"].replace("<h5>Firmware v1</h5>", "")
        self.pages["/release"] = valid["/release"].split("Nested item")[0]
        self.assertEqual(self.run_service(), [])
        self.assertEqual(self.run_service(), [])
        (error,) = self.run_service()
        for job in self.jobs:
            self.assertIn("ERROR: " + job["name"], error)
        self.assertNotIn("CHANGED:", error)
        self.pages.update(valid)
        self.assertEqual(self.run_service(), [error])
        self.pages["/firmware"] = valid["/firmware"].replace("v1", "v3")
        _, report = self.run_service()
        self.assertIn("-controller v1, adapter v2", report)
        self.assertIn("+controller v3, adapter v2", report)


if __name__ == "__main__":
    unittest.main()
