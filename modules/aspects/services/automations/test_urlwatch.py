#!/usr/bin/env python3
"""Integration test: urlwatch baseline, change, and error semantics.

Runs the real ``urlwatch`` binary (from PATH) against command jobs whose
output the test controls, with a capture script as the shell reporter.
Skipped when urlwatch is not installed; the flake check provides it.
"""

import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path


def run_urlwatch(tmp: Path, jobs: str, config: str) -> subprocess.CompletedProcess:
    (tmp / "jobs.yaml").write_text(jobs, encoding="utf-8")
    (tmp / "config.yaml").write_text(config, encoding="utf-8")
    return subprocess.run(
        [
            "urlwatch",
            "--urls",
            str(tmp / "jobs.yaml"),
            "--config",
            str(tmp / "config.yaml"),
            "--cache",
            str(tmp / "cache.db"),
        ],
        capture_output=True,
        text=True,
        timeout=60,
        check=False,
    )


@unittest.skipUnless(shutil.which("urlwatch"), "urlwatch not on PATH")
class UrlwatchIntegrationTest(unittest.TestCase):
    def test_baseline_change_unchanged_and_error(self):
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            page = tmp / "page.txt"
            page.write_text("version: 1.0\n", encoding="utf-8")
            reports = tmp / "reports.log"
            capture = tmp / "capture.py"
            capture.write_text(
                "import sys\n"
                f"with open({str(reports)!r}, 'a') as fh:\n"
                "    fh.write(sys.stdin.read())\n",
                encoding="utf-8",
            )
            jobs = f"name: Version page\ncommand: cat {page}\n"
            config = (
                "display:\n"
                "  new: false\n"
                "report:\n"
                "  text:\n"
                "    details: true\n"
                "    footer: false\n"
                "  shell:\n"
                "    enabled: true\n"
                f"    command: [{sys.executable}, {capture}]\n"
                "    ignore_stdout: true\n"
            )

            result = run_urlwatch(tmp, jobs, config)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(reports.read_text().strip(), "", "baseline reports no changes")

            # Cache timestamps are whole seconds; back-to-back runs in the
            # same second can reload the older entry as the latest one.
            time.sleep(1.1)
            page.write_text("version: 2.0\n", encoding="utf-8")
            result = run_urlwatch(tmp, jobs, config)
            self.assertEqual(result.returncode, 0, result.stderr)
            after_change = reports.read_text()
            self.assertIn("CHANGED: Version page", after_change)
            self.assertIn("+version: 2.0", after_change)
            self.assertNotIn("NEW:", after_change)

            time.sleep(1.1)
            result = run_urlwatch(tmp, jobs, config)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(
                reports.read_text().strip(),
                after_change.strip(),
                "unchanged runs add no report content",
            )

            failing = "name: Failing page\ncommand: sh -c 'echo oops >&2; exit 3'\n"
            result = run_urlwatch(tmp, failing, config)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("ERROR: Failing page", reports.read_text())


if __name__ == "__main__":
    unittest.main()
