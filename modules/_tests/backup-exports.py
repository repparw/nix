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

    def test_incomplete_upload_keeps_last_good_snapshot_until_recovery(self):
        env = dict(
            os.environ,
            RESTIC_REPOSITORY=str(self.root / "repo"),
            RESTIC_PASSWORD="fixture",
            RESTIC_CACHE_DIR=str(self.root / "cache"),
        )

        def restic(*args):
            return subprocess.check_output(["restic", *args], cwd=self.root, env=env)

        def upload(day, hour, failed=False, partial=False, checkpoint=False):
            invocation = f"{day:02}{hour:02}"
            env["INVOCATION_ID"] = invocation
            self.run_exports({"app": ["false" if failed else "true"]})
            if failed and hour == 4:
                # A second JSON document must never override the failure.
                with self.report.open("a") as report:
                    report.write('{"status":"complete"}')
            command = [
                "backup",
                "--time",
                f"2026-12-{day:02} {hour:02}:00:00",
                env["pendingTag"].replace("${INVOCATION_ID}", invocation),
                self.report.name,
            ]
            if hour == 3:
                extra = self.root / "only-on-failed-retry"
                extra.write_bytes(os.urandom(65536))
                command.append(extra.name)
            if checkpoint:
                command += ["--tag", "pre-migration"]
            if partial:
                denied = self.root / "unreadable"
                denied.write_text("private")
                denied.chmod(0)
                result = subprocess.run(
                    ["restic", *command, denied], cwd=self.root, env=env
                )
                self.assertEqual(result.returncode, 3)
            else:
                restic(*command)
                result = subprocess.run(
                    ["bash", "-e", env["postBackup"]], cwd=self.root, env=env
                )
                self.assertEqual(result.returncode, int(failed))
            return {
                s["id"]: s.get("tags", [])
                for s in json.loads(restic("snapshots", "--json"))
            }

        restic("init")
        self.report.write_text("legacy")
        restic("backup", "--time", "2026-12-15 01:00:00", self.report.name)
        initial = upload(16, 1)
        good = next(k for k, v in initial.items() if v == ["fleet-complete"])
        failed = upload(16, 2, failed=True, checkpoint=True)
        self.assertTrue(initial.keys() < failed.keys())
        # An expired failed run must release its pack even if no complete run expires.
        before = set(restic("list", "packs").splitlines())
        upload(16, 3, failed=True)
        extra_packs = set(restic("list", "packs").splitlines()) - before
        self.assertTrue(extra_packs)
        for hour in range(4, 7):
            upload(16, hour, failed=True)
        partial = upload(16, 7, partial=True)
        recovered = upload(17, 1)
        self.assertTrue(failed.keys() < recovered.keys())
        self.assertTrue(extra_packs.isdisjoint(restic("list", "packs").splitlines()))
        self.assertEqual(sum("fleet-incomplete" in v for v in recovered.values()), 4)
        self.assertTrue(any("run-1607" in v for v in recovered.values()))
        self.assertEqual(
            json.loads(restic("dump", good, "/report.json"))["status"], "complete"
        )
        (superseded,) = recovered.keys() - partial.keys()
        retry = upload(17, 2)
        self.assertIn(superseded, retry)
        self.assertIn(good, retry)
        third = upload(17, 4)
        self.assertNotIn(superseded, third)
        self.assertTrue(failed.keys() < third.keys())
        # A missing invocation must fail, even though restic tag exits 0.
        result = subprocess.run(
            ["bash", "-e", env["postBackup"]], cwd=self.root, env=env
        )
        self.assertNotEqual(result.returncode, 0)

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


unittest.main()
