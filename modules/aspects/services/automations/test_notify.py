#!/usr/bin/env python3
"""Tests for notify.py, the urlwatch shell-reporter sink.

Discord is stubbed with a recording ``discord-notify`` stand-in. Webhooks
are captured by a local HTTP server. No live delivery happens here.
"""

import json
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
NOTIFY = HERE / "notify.py"

CHANGED_REPORT = """\
===========================================================================
01. CHANGED: Example page
===========================================================================

---------------------------------------------------------------------------
CHANGED: Example page ( https://example.org/page )
---------------------------------------------------------------------------
@@ -1 +1 @@
-version: 1.0
+version: 2.0
---------------------------------------------------------------------------
"""

NEW_REPORT = """\
===========================================================================
01. NEW: Example page
===========================================================================
"""


class CaptureHandler(BaseHTTPRequestHandler):
    def do_POST(self):  # noqa: N802 - http.server API
        length = int(self.headers.get("Content-Length", 0))
        self.server.captured.append(
            {
                "path": self.path,
                "headers": dict(self.headers),
                "body": self.rfile.read(length),
            }
        )
        self.send_response(self.server.reply_status)
        self.end_headers()

    def log_message(self, *args):  # silence test output
        pass


class NotifyTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.discord_log = root / "discord.jsonl"
        stub = root / "discord-notify"
        stub.write_text(
            f"#!{sys.executable}\n"
            "import json, os, sys\n"
            "with open(os.environ['DISCORD_STUB_LOG'], 'a') as fh:\n"
            "    fh.write(json.dumps(sys.argv[1:]) + '\\n')\n"
            "sys.exit(int(os.environ.get('DISCORD_STUB_EXIT', '0')))\n",
            encoding="utf-8",
        )
        stub.chmod(0o755)
        self.stub = stub

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), CaptureHandler)
        self.server.captured = []
        self.server.reply_status = 200
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.addCleanup(self.server.shutdown)
        self.webhook_url = f"http://127.0.0.1:{self.server.server_address[1]}/hooks/whk_secret_token"

    def run_notify(self, report: str, extra_env: dict[str, str] | None = None):
        env = {
            "PATH": os.environ.get("PATH", ""),
            "DISCORD_NOTIFY": str(self.stub),
            "DISCORD_STUB_LOG": str(self.discord_log),
        }
        env.update(extra_env or {})
        return subprocess.run(
            [sys.executable, str(NOTIFY)],
            input=report,
            capture_output=True,
            text=True,
            env=env,
            timeout=30,
            check=False,
        )

    def discord_calls(self) -> list[list[str]]:
        if not self.discord_log.exists():
            return []
        return [json.loads(line) for line in self.discord_log.read_text().splitlines()]

    def test_changed_report_reaches_discord_and_webhook(self):
        report = CHANGED_REPORT + "x" * 9000
        result = self.run_notify(
            report,
            {
                "AUTOMATIONS_WEBHOOK_URLS": self.webhook_url,
                "SIDETONE_WEBHOOK_URL": self.webhook_url,
            },
        )
        self.assertEqual(result.returncode, 0, result.stderr)

        calls = self.discord_calls()
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][0], "post")
        self.assertLessEqual(len(calls[0][1]), 2000)
        self.assertTrue(calls[0][1].endswith("\u2026"))

        self.assertEqual(len(self.server.captured), 1, "same URL via both vars is posted once")
        captured = self.server.captured[0]
        payload = json.loads(captured["body"])
        self.assertTrue(payload["title"].startswith("urlwatch: CHANGED Example page"))
        self.assertLessEqual(len(payload["title"]), 80)
        self.assertLessEqual(len(payload["body"]), 8000)
        self.assertTrue(payload["body"].endswith("\u2026"))
        self.assertEqual(payload["url"], "https://example.org/page")
        self.assertTrue(captured["headers"]["Idempotency-Key"].startswith("urlwatch-"))

    def test_blank_and_new_only_reports_are_noops(self):
        for report in ("\n", NEW_REPORT):
            result = self.run_notify(report, {"SIDETONE_WEBHOOK_URL": self.webhook_url})
            self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.discord_calls(), [])
        self.assertEqual(self.server.captured, [])

    def test_webhook_failure_still_delivers_discord_and_hides_url(self):
        self.server.reply_status = 500
        result = self.run_notify(
            CHANGED_REPORT, {"SIDETONE_WEBHOOK_URL": self.webhook_url}
        )
        self.assertEqual(result.returncode, 1)
        self.assertEqual(len(self.discord_calls()), 1)
        self.assertIn("webhook 0 returned HTTP 500", result.stderr)
        self.assertNotIn("whk_secret_token", result.stderr + result.stdout)

    def test_discord_failure_is_reported_without_webhooks(self):
        result = self.run_notify(CHANGED_REPORT, {"DISCORD_STUB_EXIT": "3"})
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.server.captured, [])
        self.assertEqual(len(self.discord_calls()), 1)


if __name__ == "__main__":
    unittest.main()
