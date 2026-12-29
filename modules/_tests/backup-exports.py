import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from threading import Barrier
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("exports", sys.argv.pop(1))
exports = importlib.util.module_from_spec(spec)
spec.loader.exec_module(exports)


class ExportsTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.spec = ["systemctl", "--wait", "start", "app-export.service"]
        self.report = self.root / "report.json"

    def run_exports(self, declarations=None):
        exports.prepare(declarations or {"app": self.spec}, self.report)
        return json.loads(self.report.read_text())

    def test_runs_host_and_machine_units(self):
        machine_spec = [
            "systemctl",
            "--wait",
            "--machine=app",
            "start",
            "app-export.service",
        ]
        with patch.object(exports.subprocess, "run") as command:
            report = self.run_exports({"host": self.spec, "container": machine_spec})
        self.assertEqual(report["status"], "complete")
        self.assertEqual(report["exports"]["host"]["status"], "complete")
        self.assertEqual(report["exports"]["container"]["status"], "complete")
        command.assert_any_call(
            ["systemctl", "--wait", "start", "app-export.service"], check=True
        )
        command.assert_any_call(
            machine_spec,
            check=True,
        )
        exports.check(self.report)

    def test_incomplete_upload_keeps_last_good_snapshot_until_recovery(self):
        env = dict(
            os.environ,
            RESTIC_REPOSITORY=str(self.root / "repo"),
            RESTIC_PASSWORD="fixture",
            RESTIC_CACHE_DIR=str(self.root / "cache"),
        )

        def restic(*args):
            return subprocess.check_output(["restic", *args], cwd=self.root, env=env)

        def upload(failed=False):
            with patch.object(
                exports.subprocess,
                "run",
                side_effect=subprocess.CalledProcessError(1, "systemctl")
                if failed
                else None,
            ):
                self.run_exports()
            restic("backup", self.report.name)
            result = subprocess.run(
                ["bash", "-e", env["postBackup"]], cwd=self.root, env=env
            )
            self.assertEqual(result.returncode, int(failed))
            return {s["id"] for s in json.loads(restic("snapshots", "--json"))}

        restic("init")
        good = upload()
        incomplete = upload(failed=True)
        self.assertEqual(len(incomplete), 2)
        self.assertTrue(good < incomplete)
        self.assertEqual(
            json.loads(restic("dump", "latest", "/report.json"))["status"], "incomplete"
        )
        recovered = upload()
        self.assertEqual(len(recovered), 1)
        self.assertTrue(recovered.isdisjoint(incomplete))

    def test_parallel_exports_keep_order_and_report_failed_siblings(self):
        declarations = {
            name: [*self.spec[:-1], f"{name}.service"]
            for name in ("first", "broken", "last")
        }
        started = Barrier(len(declarations), timeout=5)

        def fake_run(cmd, check=True):
            started.wait()
            if cmd[-1] == "broken.service":
                raise subprocess.CalledProcessError(1, cmd)

        with patch.object(exports.subprocess, "run", side_effect=fake_run):
            report = self.run_exports(declarations)
        self.assertEqual(report["status"], "incomplete")
        self.assertEqual(
            [(k, v["status"]) for k, v in report["exports"].items()],
            [("first", "complete"), ("broken", "failed"), ("last", "complete")],
        )
        with self.assertRaises(SystemExit):
            exports.check(self.report)


unittest.main()
