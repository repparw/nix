import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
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
        self.source = self.root / "export"
        self.source.mkdir()
        self.spec = {"unit": "app-export.service", "machine": None, "statusFile": None}
        self.report = self.root / "report.json"

    def run_exports(self, declarations=None):
        exports.prepare(declarations or {"app": self.spec}, self.report)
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

    def test_manifest_and_database_must_be_usable_before_retention(self):
        manifest = self.source / "manifest.json"
        self.spec["statusFile"] = str(manifest)
        database = self.source / "app.db"
        outside = self.root / "outside.db"
        outside.write_bytes(b"other")
        (self.source / "escape").symlink_to(outside)

        def incomplete():
            self.assertEqual(self.run_exports()["status"], "incomplete")
            with self.assertRaises(SystemExit):
                exports.check(self.report)

        with patch.object(exports.subprocess, "run"):
            incomplete()
            for paths in (
                [],
                ["../outside.db"],
                [str(outside)],
                ["escape"],
            ):
                with self.subTest(paths=paths):
                    manifest.write_text(json.dumps({"sqlite": paths}))
                    incomplete()
            manifest.write_text(json.dumps({"sqlite": ["app.db"]}))
            incomplete()
            database.touch()
            incomplete()
            database.write_bytes(b"snapshot")
            os.utime(manifest, (1, 1))
            incomplete()
            os.utime(manifest, None)
            self.assertEqual(self.run_exports()["status"], "complete")
            exports.check(self.report)

    def test_runs_exports_in_parallel_with_deterministic_order(self):
        declarations = {
            name: {"unit": f"{name}.service", "machine": None, "statusFile": None}
            for name in ("grafana", "miniflux", "paperless", "wealthfolio")
        }
        start = time.monotonic()
        with patch.object(
            exports.subprocess, "run", side_effect=lambda *_, **__: time.sleep(0.2)
        ):
            report = self.run_exports(declarations)
        self.assertLess(time.monotonic() - start, 0.4)
        self.assertEqual(report["status"], "complete")
        self.assertEqual(list(report["exports"]), list(declarations))
        exports.check(self.report)

    def test_parallel_failure_does_not_block_siblings(self):
        declarations = {
            name: {"unit": f"{name}.service", "machine": None, "statusFile": None}
            for name in ("alpha", "broken", "omega")
        }

        def fake_run(cmd, check=True):
            if cmd[-1] == "broken.service":
                raise subprocess.CalledProcessError(1, cmd)
            time.sleep(0.1)

        with patch.object(exports.subprocess, "run", side_effect=fake_run):
            report = self.run_exports(declarations)
        self.assertEqual(report["status"], "incomplete")
        self.assertEqual(
            {k: v["status"] for k, v in report["exports"].items()},
            {"alpha": "complete", "broken": "failed", "omega": "complete"},
        )
        with self.assertRaises(SystemExit):
            exports.check(self.report)


unittest.main()
