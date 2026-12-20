import hashlib
import importlib.util
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import closing
from pathlib import Path
from unittest.mock import patch


def _load_module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


exports = _load_module("exports", sys.argv.pop(1))
if len(sys.argv) > 1 and not sys.argv[1].startswith("-"):
    pi_export_path = Path(sys.argv.pop(1))
else:
    pi_export_path = (
        Path(__file__).resolve().parent.parent / "scripts" / "pi-services-export.py"
    )
pi_export = _load_module("pi_export", pi_export_path)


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


class SqliteExportRestoreAndPreservationTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.live = self.root / "live"
        self.state = self.root / "export"
        self.restore = self.root / "restore"
        (self.live / "hass").mkdir(parents=True)
        self.state.mkdir()
        self.restore.mkdir()
        self.current = self.state / "current"
        self.report = self.root / "report.json"
        self.status_file = self.state / ".export-status.json"
        self.complete_marker = self.state / ".export-complete"
        self.spec = {
            "unit": "pi-services-backup.service",
            "machine": None,
            "statusFile": str(self.status_file),
        }

        self.live_hass = self.live / "hass" / "home-assistant_v2.db"
        self.live_jobs = self.live / "jobs.db"
        self.live_sample = self.live / "sample-app.db"
        self.exported_hass = self.current / "hass" / "home-assistant_v2.db"
        self.exported_jobs = self.current / "jobs.db"
        self.exported_sample = self.current / "sample-app.db"

        self.hass_conn = self._create_hass_db(self.live_hass)
        self.addCleanup(self.hass_conn.close)
        self.jobs_conn = self._create_jobs_db(self.live_jobs)
        self.addCleanup(self.jobs_conn.close)
        self.sample_conn = self._create_sample_db(self.live_sample)
        self.addCleanup(self.sample_conn.close)

    def _create_hass_db(self, path):
        conn = sqlite3.connect(path)
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("PRAGMA wal_autocheckpoint=0")
        conn.execute(
            "CREATE TABLE states (id INTEGER PRIMARY KEY, entity TEXT NOT NULL, state TEXT NOT NULL)"
        )
        conn.execute(
            "INSERT INTO states (id, entity, state) VALUES (?, ?, ?)",
            (1, "sensor.backup", "ready"),
        )
        conn.commit()
        return conn

    def _create_jobs_db(self, path):
        conn = sqlite3.connect(path)
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("PRAGMA wal_autocheckpoint=0")
        conn.execute(
            "CREATE TABLE companies (id INTEGER PRIMARY KEY, name TEXT NOT NULL)"
        )
        conn.execute(
            "CREATE TABLE applications ("
            "id INTEGER PRIMARY KEY, "
            "company_id INTEGER NOT NULL REFERENCES companies(id), "
            "role TEXT NOT NULL, "
            "status TEXT NOT NULL)"
        )
        conn.executemany(
            "INSERT INTO companies (id, name) VALUES (?, ?)",
            [(1, "Acme Corp"), (2, "Globex")],
        )
        conn.executemany(
            "INSERT INTO applications (id, company_id, role, status) VALUES (?, ?, ?, ?)",
            [
                (10, 1, "Platform Engineer", "interview"),
                (11, 2, "Site Reliability Engineer", "applied"),
            ],
        )
        conn.commit()
        return conn

    def _create_sample_db(self, path):
        conn = sqlite3.connect(path)
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("PRAGMA wal_autocheckpoint=0")
        conn.execute(
            "CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT NOT NULL, body TEXT NOT NULL)"
        )
        conn.executemany(
            "INSERT INTO notes (id, title, body) VALUES (?, ?, ?)",
            [
                (1, "runbook", "verify vacuum snapshot"),
                (2, "checklist", "preserve last good backup"),
            ],
        )
        conn.commit()
        return conn

    def _sha256(self, path):
        return hashlib.sha256(path.read_bytes()).hexdigest()

    def _integrity_check(self, path):
        with closing(
            sqlite3.connect(f"{path.as_uri()}?mode=ro", uri=True)
        ) as connection:
            return connection.execute("PRAGMA integrity_check").fetchall()

    def _write_complete_artifacts(self):
        self.status_file.write_text(
            json.dumps(
                {
                    "schemaVersion": 1,
                    "status": "complete",
                    "databases": {
                        "hass/home-assistant_v2.db": {"status": "ok"},
                        "jobs.db": {"status": "ok"},
                        "sample-app.db": {"status": "ok"},
                    },
                    "failures": [],
                }
            )
        )
        self.complete_marker.write_text("verified\n")

    def _run_production_export(self, write_artifacts=True):
        real_run = subprocess.run

        def dispatch_run(cmd, *args, **kwargs):
            if cmd and cmd[0] == "systemctl":
                pi_export.prepare(self.live, self.state, os.getuid(), os.getgid())
                if write_artifacts:
                    self._write_complete_artifacts()
                return None
            return real_run(cmd, *args, **kwargs)

        with patch.object(exports.subprocess, "run", side_effect=dispatch_run):
            exports.prepare({"pi-services": self.spec}, self.report)
        return json.loads(self.report.read_text())

    def test_atomic_wal_export_and_isolated_restore(self):
        self.assertTrue((self.live / "hass" / "home-assistant_v2.db-wal").is_file())
        self.assertTrue((self.live / "jobs.db-wal").is_file())
        self.assertTrue((self.live / "sample-app.db-wal").is_file())

        report = self._run_production_export()
        self.assertEqual(report["status"], "complete")
        self.assertEqual(report["exports"]["pi-services"]["status"], "complete")
        exports.check(self.report)

        self.assertTrue(self.current.is_symlink())
        self.assertFalse((self.current / "jobs.db-wal").exists())
        self.assertFalse((self.current / "sample-app.db-wal").exists())
        self.assertFalse((self.current / "hass" / "home-assistant_v2.db-wal").exists())
        self.assertEqual(
            json.loads((self.current / ".pi-services-export.json").read_text())[
                "sqlite"
            ],
            ["hass/home-assistant_v2.db", "jobs.db", "sample-app.db"],
        )

        restored_hass = self.restore / "home-assistant_v2.db"
        restored_jobs = self.restore / "jobs.db"
        restored_sample = self.restore / "sample-app.db"
        shutil.copy2(self.exported_hass, restored_hass)
        shutil.copy2(self.exported_jobs, restored_jobs)
        shutil.copy2(self.exported_sample, restored_sample)

        self.assertEqual(
            sorted(p.name for p in self.restore.iterdir()),
            ["home-assistant_v2.db", "jobs.db", "sample-app.db"],
        )
        self.assertEqual(self._integrity_check(restored_hass), [("ok",)])
        self.assertEqual(self._integrity_check(restored_jobs), [("ok",)])
        self.assertEqual(self._integrity_check(restored_sample), [("ok",)])

        with closing(
            sqlite3.connect(f"{restored_hass.as_uri()}?mode=ro", uri=True)
        ) as connection:
            self.assertEqual(
                connection.execute(
                    "SELECT id, entity, state FROM states ORDER BY id"
                ).fetchall(),
                [(1, "sensor.backup", "ready")],
            )

        with closing(
            sqlite3.connect(f"{restored_jobs.as_uri()}?mode=ro", uri=True)
        ) as connection:
            self.assertEqual(
                connection.execute(
                    "SELECT id, name FROM companies ORDER BY id"
                ).fetchall(),
                [(1, "Acme Corp"), (2, "Globex")],
            )
            self.assertEqual(
                connection.execute(
                    "SELECT id, company_id, role, status FROM applications ORDER BY id"
                ).fetchall(),
                [
                    (10, 1, "Platform Engineer", "interview"),
                    (11, 2, "Site Reliability Engineer", "applied"),
                ],
            )

        with closing(
            sqlite3.connect(f"{restored_sample.as_uri()}?mode=ro", uri=True)
        ) as connection:
            self.assertEqual(
                connection.execute(
                    "SELECT id, title, body FROM notes ORDER BY id"
                ).fetchall(),
                [
                    (1, "runbook", "verify vacuum snapshot"),
                    (2, "checklist", "preserve last good backup"),
                ],
            )

    def test_failed_export_preserves_last_good_backups_byte_identically(self):
        self._run_production_export()
        previous_generation = self.current.resolve()
        good_hass_sha = self._sha256(self.exported_hass)
        good_jobs_sha = self._sha256(self.exported_jobs)
        good_sample_sha = self._sha256(self.exported_sample)

        self.jobs_conn.execute(
            "INSERT INTO companies (id, name) VALUES (?, ?)", (3, "Initech")
        )
        self.jobs_conn.execute(
            "INSERT INTO applications (id, company_id, role, status) VALUES (?, ?, ?, ?)",
            (12, 3, "Staff Engineer", "offer"),
        )
        self.jobs_conn.commit()

        real_snapshot = pi_export.snapshot_database
        snapshotted = []

        def failing_snapshot(source, destination):
            if source.name == "sample-app.db":
                raise subprocess.CalledProcessError(1, ["sqlite3", source.name])
            real_snapshot(source, destination)
            snapshotted.append(source.name)

        with patch.object(pi_export, "snapshot_database", side_effect=failing_snapshot):
            report = self._run_production_export()

        self.assertIn("jobs.db", snapshotted)
        self.assertEqual(report["status"], "incomplete")
        self.assertEqual(report["exports"]["pi-services"]["status"], "failed")

        pruned = False
        with self.assertRaises(SystemExit) as exit_context:
            exports.check(self.report)
            pruned = True
        self.assertTrue(exit_context.exception.code)
        self.assertFalse(pruned)

        self.assertEqual(self.current.resolve(), previous_generation)
        self.assertEqual(list(self.state.glob("snapshot-*")), [previous_generation])
        self.assertEqual(list(self.state.glob(".current-*")), [])
        self.assertEqual(self._sha256(self.exported_hass), good_hass_sha)
        self.assertEqual(self._sha256(self.exported_jobs), good_jobs_sha)
        self.assertEqual(self._sha256(self.exported_sample), good_sample_sha)
        self.assertEqual(self._integrity_check(self.exported_hass), [("ok",)])
        self.assertEqual(self._integrity_check(self.exported_jobs), [("ok",)])
        self.assertEqual(self._integrity_check(self.exported_sample), [("ok",)])

        with closing(
            sqlite3.connect(f"{self.exported_jobs.as_uri()}?mode=ro", uri=True)
        ) as connection:
            self.assertEqual(
                connection.execute(
                    "SELECT id, name FROM companies ORDER BY id"
                ).fetchall(),
                [(1, "Acme Corp"), (2, "Globex")],
            )

    def test_failed_publish_replace_preserves_last_good_backups_byte_identically(self):
        self._run_production_export()
        previous_generation = self.current.resolve()
        good_hass_sha = self._sha256(self.exported_hass)
        good_jobs_sha = self._sha256(self.exported_jobs)
        good_sample_sha = self._sha256(self.exported_sample)

        self.jobs_conn.execute(
            "INSERT INTO companies (id, name) VALUES (?, ?)", (3, "Initech")
        )
        self.jobs_conn.commit()

        with patch.object(
            pi_export.os,
            "replace",
            side_effect=OSError("simulated atomic replace failure"),
        ):
            report = self._run_production_export()

        self.assertEqual(report["status"], "incomplete")
        self.assertEqual(report["exports"]["pi-services"]["status"], "failed")

        with self.assertRaises(SystemExit) as exit_context:
            exports.check(self.report)
        self.assertTrue(exit_context.exception.code)

        self.assertEqual(self.current.resolve(), previous_generation)
        self.assertEqual(list(self.state.glob("snapshot-*")), [previous_generation])
        self.assertEqual(list(self.state.glob(".current-*")), [])
        self.assertEqual(self._sha256(self.exported_hass), good_hass_sha)
        self.assertEqual(self._sha256(self.exported_jobs), good_jobs_sha)
        self.assertEqual(self._sha256(self.exported_sample), good_sample_sha)

        with closing(
            sqlite3.connect(f"{self.exported_jobs.as_uri()}?mode=ro", uri=True)
        ) as connection:
            self.assertEqual(
                connection.execute(
                    "SELECT id, name FROM companies ORDER BY id"
                ).fetchall(),
                [(1, "Acme Corp"), (2, "Globex")],
            )

    def test_missing_export_artifacts_fail_check_and_preserve_backups(self):
        self._run_production_export()
        good_jobs_sha = self._sha256(self.exported_jobs)
        good_sample_sha = self._sha256(self.exported_sample)

        self.complete_marker.unlink()
        with patch.object(exports.subprocess, "run"):
            exports.prepare({"pi-services": self.spec}, self.report)
        missing_marker_report = json.loads(self.report.read_text())
        self.assertEqual(missing_marker_report["status"], "incomplete")
        self.assertEqual(
            missing_marker_report["exports"]["pi-services"]["status"], "failed"
        )
        with self.assertRaises(SystemExit) as exit_context:
            exports.check(self.report)
        self.assertTrue(exit_context.exception.code)
        self.assertEqual(self._sha256(self.exported_jobs), good_jobs_sha)
        self.assertEqual(self._sha256(self.exported_sample), good_sample_sha)

        self.complete_marker.write_text("verified\n")
        self.status_file.unlink()
        with patch.object(exports.subprocess, "run"):
            exports.prepare({"pi-services": self.spec}, self.report)
        missing_status_report = json.loads(self.report.read_text())
        self.assertEqual(missing_status_report["status"], "incomplete")
        self.assertEqual(
            missing_status_report["exports"]["pi-services"]["status"], "failed"
        )
        with self.assertRaises(SystemExit) as exit_context:
            exports.check(self.report)
        self.assertTrue(exit_context.exception.code)
        self.assertEqual(self._sha256(self.exported_jobs), good_jobs_sha)
        self.assertEqual(self._sha256(self.exported_sample), good_sample_sha)

    def test_stale_degraded_status_fails_check_and_preserves_backups(self):
        self._run_production_export()
        good_jobs_sha = self._sha256(self.exported_jobs)
        good_sample_sha = self._sha256(self.exported_sample)

        self.status_file.write_text(
            json.dumps(
                {
                    "schemaVersion": 1,
                    "status": "degraded",
                    "databases": {
                        "jobs.db": {"status": "stale"},
                        "sample-app.db": {"status": "ok"},
                    },
                    "failures": [
                        {
                            "path": "jobs.db",
                            "status": "stale",
                            "verifiedAt": 1700000000,
                        }
                    ],
                }
            )
        )
        with patch.object(exports.subprocess, "run"):
            exports.prepare({"pi-services": self.spec}, self.report)
        report = json.loads(self.report.read_text())

        self.assertEqual(report["status"], "incomplete")
        self.assertEqual(report["exports"]["pi-services"]["status"], "degraded")
        self.assertEqual(
            report["exports"]["pi-services"]["databaseFailures"],
            [{"path": "jobs.db", "status": "stale", "verifiedAt": 1700000000}],
        )
        with self.assertRaises(SystemExit) as exit_context:
            exports.check(self.report)
        self.assertTrue(exit_context.exception.code)
        self.assertEqual(self._sha256(self.exported_jobs), good_jobs_sha)
        self.assertEqual(self._sha256(self.exported_sample), good_sample_sha)


unittest.main()
