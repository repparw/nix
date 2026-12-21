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

    def write_manifest(self, sqlite_paths=None):
        manifest = self.source / ".pi-services-export.json"
        manifest.write_text(
            json.dumps(
                {
                    "sqlite": (
                        sqlite_paths
                        if sqlite_paths is not None
                        else ["hass/home-assistant_v2.db"]
                    ),
                    "excluded": [],
                }
            )
            + "\n"
        )
        return manifest, self.spec | {"statusFile": str(manifest)}

    def write_db(self, relative="hass/home-assistant_v2.db", content=b"sqlite-data"):
        db = self.source / relative
        db.parent.mkdir(parents=True, exist_ok=True)
        db.write_bytes(content)
        return db

    def test_stale_manifest_fails_export(self):
        self.write_db()
        manifest, pi_services = self.write_manifest()
        stale = time.time() - exports.MAX_STATUS_AGE_SECONDS - 60
        os.utime(manifest, (stale, stale))
        with patch.object(exports.subprocess, "run"):
            report = self.run_exports({"pi-services": pi_services})
        self.assertEqual(report["status"], "incomplete")
        self.assertEqual(report["exports"]["pi-services"]["status"], "failed")
        with self.assertRaises(SystemExit):
            exports.check(self.report)

    def test_missing_manifest_database_fails_export(self):
        _, pi_services = self.write_manifest(["hass/home-assistant_v2.db"])
        with patch.object(exports.subprocess, "run"):
            report = self.run_exports({"pi-services": pi_services})
        self.assertEqual(report["status"], "incomplete")
        self.assertEqual(report["exports"]["pi-services"]["status"], "failed")
        with self.assertRaises(SystemExit):
            exports.check(self.report)

        db = self.write_db("hass/home-assistant_v2.db", b"sqlite-data")
        old_mtime = time.time() - exports.MAX_STATUS_AGE_SECONDS * 10
        os.utime(db, (old_mtime, old_mtime))
        with patch.object(exports.subprocess, "run"):
            report = self.run_exports({"pi-services": pi_services})
        self.assertEqual(report["status"], "complete")
        exports.check(self.report)

    def test_empty_manifest_database_fails_export(self):
        self.write_db("hass/home-assistant_v2.db", b"")
        _, pi_services = self.write_manifest(["hass/home-assistant_v2.db"])
        with patch.object(exports.subprocess, "run"):
            report = self.run_exports({"pi-services": pi_services})
        self.assertEqual(report["status"], "incomplete")
        self.assertEqual(report["exports"]["pi-services"]["status"], "failed")
        with self.assertRaises(SystemExit):
            exports.check(self.report)

    def test_empty_sqlite_list_fails_export(self):
        _, pi_services = self.write_manifest([])
        with patch.object(exports.subprocess, "run"):
            report = self.run_exports({"pi-services": pi_services})
        self.assertEqual(report["status"], "incomplete")
        self.assertEqual(report["exports"]["pi-services"]["status"], "failed")
        with self.assertRaises(SystemExit):
            exports.check(self.report)

    def test_manifest_database_path_traversal_fails_export(self):
        outside = self.root / "outside.db"
        outside.write_bytes(b"secret")
        for bad_path in ("../outside.db", str(outside), ""):
            with self.subTest(bad_path=bad_path):
                _, pi_services = self.write_manifest([bad_path])
                with patch.object(exports.subprocess, "run"):
                    report = self.run_exports({"pi-services": pi_services})
                self.assertEqual(report["status"], "incomplete")
                self.assertEqual(report["exports"]["pi-services"]["status"], "failed")
                with self.assertRaises(SystemExit):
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
