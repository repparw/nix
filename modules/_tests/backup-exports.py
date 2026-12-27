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

    def test_incomplete_retry_cannot_displace_a_complete_daily_snapshot(self):
        env = dict(
            os.environ,
            RESTIC_REPOSITORY=str(self.root / "repo"),
            RESTIC_PASSWORD="fixture",
            RESTIC_CACHE_DIR=str(self.root / "cache"),
        )

        def restic(*args):
            return subprocess.check_output(["restic", *args], cwd=self.root, env=env)

        declarations = self.root / "units.json"
        declarations.write_text(json.dumps({"app": self.spec}))
        tags = self.root / "exports.env"
        systemctl = self.root / "systemctl"
        systemctl.write_text('#!/bin/sh\nexit "$FAIL"\n')
        systemctl.chmod(0o700)

        def upload(when, failed=False):
            subprocess.run(
                [sys.executable, exports.__file__, declarations, self.report, tags],
                env=dict(env, PATH=f"{self.root}:{env['PATH']}", FAIL=str(int(failed))),
                check=True,
            )
            key, status = tags.read_text().strip().split("=")
            self.assertEqual(key, "BACKUP_EXPORT_STATUS")
            self.assertEqual(status, "incomplete" if failed else "complete")
            env.update(
                INVOCATION_ID=when.replace(" ", "-"), BACKUP_EXPORT_STATUS=status
            )
            restic(
                "backup",
                "--time",
                when,
                f"--tag=pending-{env['INVOCATION_ID']}",
                self.report.name,
            )
            result = subprocess.run(
                ["bash", "-e", env["postBackup"]], cwd=self.root, env=env
            )
            self.assertEqual(result.returncode, int(failed))
            return {s["id"] for s in json.loads(restic("snapshots", "--json"))}

        restic("init")
        # Older reports shared one untagged group. Do not prune it by timestamp.
        for hour in ("00", "01", "02"):
            self.report.write_text(hour)
            restic("backup", "--time", f"2026-12-15 {hour}:00:00", self.report.name)
        first = upload("2026-12-16 01:00:00")
        self.assertEqual(len(first), 4)
        good = upload("2026-12-17 01:00:00")
        (complete_id,) = good - first
        incomplete = upload("2026-12-17 02:00:00", failed=True)
        self.assertTrue(good < incomplete)
        self.assertEqual(
            json.loads(restic("dump", "latest", "/report.json"))["status"], "incomplete"
        )
        recovered = upload("2026-12-18 01:00:00")
        self.assertIn(complete_id, recovered)
        self.assertEqual(
            json.loads(restic("dump", complete_id, "/report.json"))["status"],
            "complete",
        )
        # Retention still removes superseded complete backups within the same day.
        latest = upload("2026-12-18 02:00:00")
        self.assertIn(complete_id, latest)
        (superseded_id,) = recovered - incomplete
        self.assertNotIn(superseded_id, latest)
        self.assertTrue(first < latest)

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

    def test_parallel_exports_keep_order_and_report_failed_siblings(self):
        declarations = {
            name: dict(self.spec, unit=f"{name}.service")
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
