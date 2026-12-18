import importlib.util
import json
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("exports", sys.argv.pop(1))
exports = importlib.util.module_from_spec(spec)
spec.loader.exec_module(exports)


class ExportsTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.source = self.root / "export"
        self.source.mkdir()
        self.spec = {"unit": "app-export.service", "machine": None, "statusFile": None}
        self.report = self.root / "report.json"

    def run_exports(self, declarations=None, **kwargs):
        exports.prepare(declarations or {"app": self.spec}, self.report, **kwargs)
        return json.loads(self.report.read_text())

    def test_runs_host_and_machine_units(self):
        machine_spec = {
            "unit": "app-export.service",
            "machine": "app",
            "statusFile": None,
        }
        with patch.object(exports.subprocess, "run") as command:
            report = self.run_exports({"host": self.spec, "container": machine_spec})
        self.assertEqual(report["status"], "complete")
        self.assertEqual(report["exports"]["host"]["status"], "complete")
        self.assertEqual(report["exports"]["container"]["status"], "complete")
        command.assert_any_call(
            ["systemctl", "--wait", "start", "app-export.service"], check=True
        )
        command.assert_any_call(
            ["systemctl", "--wait", "--machine", "app", "start", "app-export.service"],
            check=True,
        )
        exports.check(self.report)

    def test_failed_producer_does_not_block_other_exports(self):
        failed = {"unit": "broken.service", "machine": None, "statusFile": None}
        other = {"unit": "ok.service", "machine": None, "statusFile": None}

        def fake_run(cmd, check=True):
            if "broken.service" in cmd:
                raise subprocess.CalledProcessError(1, cmd)

        with patch.object(exports.subprocess, "run", side_effect=fake_run):
            report = self.run_exports({"broken": failed, "ok": other})
        self.assertEqual(report["status"], "incomplete")
        self.assertEqual(report["exports"]["broken"]["status"], "failed")
        self.assertEqual(report["exports"]["ok"]["status"], "complete")
        with self.assertRaises(SystemExit):
            exports.check(self.report)

    def test_degraded_home_export_is_not_complete(self):
        status = self.source / ".export-status.json"
        status.write_text(
            json.dumps(
                {
                    "schemaVersion": 1,
                    "status": "degraded",
                    "databases": {},
                    "failures": [
                        {
                            "path": "opencode.db",
                            "status": "stale",
                            "verifiedAt": 1700000000,
                        }
                    ],
                }
            )
        )
        home = self.spec | {"statusFile": str(status)}
        with patch.object(exports.subprocess, "run"):
            report = self.run_exports({"home": home})
        self.assertEqual(report["status"], "incomplete")
        self.assertEqual(report["exports"]["home"]["status"], "degraded")
        with self.assertRaises(SystemExit):
            exports.check(self.report)

    def test_complete_home_export_requires_marker(self):
        status = self.source / ".export-status.json"
        status.write_text(
            json.dumps(
                {
                    "schemaVersion": 1,
                    "status": "complete",
                    "databases": {},
                    "failures": [],
                }
            )
        )
        home = self.spec | {"statusFile": str(status)}
        with patch.object(exports.subprocess, "run"):
            self.assertEqual(self.run_exports({"home": home})["status"], "incomplete")
            (self.source / ".export-complete").write_text("verified\n")
            self.assertEqual(self.run_exports({"home": home})["status"], "complete")
        exports.check(self.report)

    def test_runs_four_exports_in_parallel_with_deterministic_order(self):
        declarations = {
            name: {"unit": f"{name}.service", "machine": None, "statusFile": None}
            for name in ("grafana", "miniflux", "paperless", "wealthfolio")
        }

        def slow_run(cmd, check=True):
            time.sleep(0.2)

        start = time.monotonic()
        with patch.object(exports.subprocess, "run", side_effect=slow_run):
            report = self.run_exports(declarations, max_workers=4)
        elapsed = time.monotonic() - start

        self.assertLess(elapsed, 0.4)
        self.assertEqual(report["status"], "complete")
        self.assertEqual(list(report["exports"].keys()), list(declarations.keys()))
        exports.check(self.report)

    def test_enforces_max_workers_bound(self):
        declarations = {
            f"svc-{idx}": {
                "unit": f"svc-{idx}.service",
                "machine": None,
                "statusFile": None,
            }
            for idx in range(6)
        }
        lock = threading.Lock()
        active = 0
        peak = 0

        def bounded_run(cmd, check=True):
            nonlocal active, peak
            with lock:
                active += 1
                peak = max(peak, active)
            try:
                time.sleep(0.05)
            finally:
                with lock:
                    active -= 1

        with patch.object(exports.subprocess, "run", side_effect=bounded_run):
            report = self.run_exports(declarations, max_workers=2)

        self.assertEqual(report["status"], "complete")
        self.assertEqual(peak, 2)
        self.assertEqual(list(report["exports"].keys()), list(declarations.keys()))

    def test_parallel_failure_does_not_block_siblings(self):
        declarations = {
            "alpha": {"unit": "alpha.service", "machine": None, "statusFile": None},
            "broken": {"unit": "broken.service", "machine": None, "statusFile": None},
            "omega": {"unit": "omega.service", "machine": None, "statusFile": None},
        }
        completed = []
        lock = threading.Lock()

        def fake_run(cmd, check=True):
            unit = cmd[-1]
            if unit == "broken.service":
                raise subprocess.CalledProcessError(1, cmd)
            time.sleep(0.1)
            with lock:
                completed.append(unit)

        with patch.object(exports.subprocess, "run", side_effect=fake_run):
            report = self.run_exports(declarations, max_workers=3)

        self.assertEqual(sorted(completed), ["alpha.service", "omega.service"])
        self.assertEqual(report["status"], "incomplete")
        self.assertEqual(report["exports"]["alpha"]["status"], "complete")
        self.assertEqual(report["exports"]["broken"]["status"], "failed")
        self.assertEqual(report["exports"]["omega"]["status"], "complete")
        with self.assertRaises(SystemExit):
            exports.check(self.report)

    def test_rejects_non_positive_max_workers(self):
        with self.assertRaises(ValueError):
            self.run_exports(max_workers=0)

    def test_cli_main_supports_max_workers_and_check(self):
        exports_file = self.root / "exports.json"
        exports_file.write_text(json.dumps({"app": self.spec}))
        with patch.object(exports.subprocess, "run") as command:
            exports.main(
                [
                    str(exports_file),
                    str(self.report),
                    "--max-workers",
                    "2",
                ]
            )
        command.assert_called_once_with(
            ["systemctl", "--wait", "start", "app-export.service"], check=True
        )
        exports.main(["--check", str(self.report)])


unittest.main()
