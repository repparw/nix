"""Exercise private exports and rsync's source-error deletion guard."""

import hashlib
import importlib.util
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from contextlib import closing
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("export", sys.argv.pop(1))
export = importlib.util.module_from_spec(spec)
spec.loader.exec_module(export)


class ServicesExport(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.source = self.root / "services"
        self.state = self.root / "export"
        (self.source / "hass").mkdir(parents=True)
        self.database = sqlite3.connect(self.source / "hass/home-assistant_v2.db")
        self.addCleanup(self.database.close)
        self.database.execute("PRAGMA journal_mode=WAL")
        self.database.execute("CREATE TABLE messages(value TEXT)")
        self.database.execute("INSERT INTO messages VALUES ('committed WAL record')")
        self.database.commit()

    def prepare(self):
        export.prepare(self.source, self.state, os.getuid(), os.getgid())
        return self.state / "current"

    def test_private_readable_export_includes_wal_and_historical_data(self):
        for directory in ["hermes", "pihole", "hass-nixos-trial"]:
            (self.source / directory).mkdir(mode=0o700)
            (self.source / directory / "private.conf").write_text("fixture")
        (self.source / "dns").mkdir()
        for name in ["listener.conf", "resolved.conf"]:
            (self.source / "dns" / name).symlink_to("/missing-obsolete-config")
        source_mode = (self.source / "hermes").stat().st_mode
        current = self.prepare()
        with sqlite3.connect(current / "hass/home-assistant_v2.db") as snapshot:
            self.assertEqual(
                snapshot.execute("SELECT value FROM messages").fetchall(),
                [("committed WAL record",)],
            )
            self.assertEqual(
                snapshot.execute("PRAGMA integrity_check").fetchall(), [("ok",)]
            )
        self.assertFalse((current / "hass/home-assistant_v2.db-wal").exists())
        self.assertFalse((current / "dns/listener.conf").exists())
        self.assertFalse((current / "dns/resolved.conf").exists())
        for directory in ["hermes", "pihole", "hass-nixos-trial"]:
            path = current / directory / "private.conf"
            self.assertEqual(path.read_text(), "fixture")
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            self.assertEqual(path.parent.stat().st_mode & 0o777, 0o700)
        self.assertEqual((self.source / "hermes").stat().st_mode, source_mode)
        self.assertEqual(
            json.loads((current / ".pi-services-export.json").read_text())["sqlite"],
            ["hass/home-assistant_v2.db"],
        )
        destination = self.root / "mirror"
        destination.mkdir()
        result = subprocess.run(
            ["rsync", "-aL", "--delete-after", str(current) + "/", str(destination)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((destination / "hermes/private.conf").read_text(), "fixture")

    def test_failed_export_does_not_publish_or_remove_previous_generation(self):
        previous = self.prepare().resolve()
        (self.source / "escape").symlink_to("/etc/passwd")
        with self.assertRaisesRegex(ValueError, "escapes permitted source"):
            self.prepare()
        self.assertEqual((self.state / "current").resolve(), previous)
        self.assertTrue((previous / "hass/home-assistant_v2.db").is_file())
        self.assertEqual(list(self.state.glob("snapshot-*")), [previous])

    def test_missing_active_database_preserves_previous_export(self):
        previous = self.prepare().resolve()
        self.database.close()
        (self.source / "hass/home-assistant_v2.db").unlink()
        with self.assertRaisesRegex(ValueError, "required Home Assistant database"):
            self.prepare()
        self.assertEqual((self.state / "current").resolve(), previous)

    def test_nonregular_replacement_does_not_block_reader(self):
        fifo = self.source / "replacement"
        os.mkfifo(fifo)
        code = """
import importlib.util, os, pathlib, sys
spec = importlib.util.spec_from_file_location('export', sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
try:
    module.secure_open(pathlib.Path(sys.argv[2]), os.O_RDONLY)
except ValueError as error:
    assert 'file type changed' in str(error)
else:
    raise AssertionError('nonregular file accepted')
"""
        result = subprocess.run(
            [sys.executable, "-c", code, export.__file__, str(fifo)],
            capture_output=True,
            text=True,
            timeout=3,
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_rsync_source_error_inhibits_deletion(self):
        if os.getuid() == 0:
            self.skipTest("unreadable-file fixture requires an unprivileged process")
        source = self.root / "unreadable"
        destination = self.root / "mirror"
        source.mkdir()
        destination.mkdir()
        (destination / "retain-on-error").write_text("old backup")
        (source / "blocked").mkdir(mode=0)
        self.addCleanup((source / "blocked").chmod, 0o700)
        result = subprocess.run(
            ["rsync", "-a", "--delete-after", str(source) + "/", str(destination)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 23, result.stderr)
        self.assertTrue((destination / "retain-on-error").exists())
        self.assertIn("skipping file deletion", result.stdout + result.stderr)

    def test_prepare_reuses_dir_fd_and_opens_regular_files_once(self):
        nested = self.source / "app" / "level1" / "level2"
        nested.mkdir(parents=True)
        (nested / "empty.txt").write_bytes(b"")
        (nested / "short.txt").write_bytes(b"short")
        (nested / "regular.txt").write_bytes(b"0123456789abcdef-rest")
        executable = nested / "run.sh"
        executable.write_bytes(b"#!/bin/sh\necho ok\n")
        executable.chmod(0o755)

        child_opens = []
        original_open = os.open

        def counting_open(path, flags, *args, **kwargs):
            if kwargs.get("dir_fd") is not None:
                child_opens.append(path)
            return original_open(path, flags, *args, **kwargs)

        export.os.open = counting_open
        try:
            current = self.prepare()
        finally:
            export.os.open = original_open

        for name in ("empty.txt", "short.txt", "regular.txt", "run.sh"):
            self.assertEqual(child_opens.count(name), 1)
        self.assertEqual((current / "app/level1/level2/empty.txt").read_bytes(), b"")
        self.assertEqual(
            (current / "app/level1/level2/short.txt").read_bytes(), b"short"
        )
        self.assertEqual(
            (current / "app/level1/level2/regular.txt").read_bytes(),
            b"0123456789abcdef-rest",
        )
        self.assertEqual(
            (current / "app/level1/level2/run.sh").stat().st_mode & 0o777, 0o700
        )

    def test_regular_wal_beside_symlinked_database_is_not_published(self):
        linked = self.source / "linked"
        linked.mkdir()
        (linked / "home-assistant_v2.db").symlink_to(
            self.source / "hass/home-assistant_v2.db"
        )
        (linked / "home-assistant_v2.db-wal").write_bytes(
            (self.source / "hass/home-assistant_v2.db-wal").read_bytes()
        )

        current = self.prepare()
        self.assertFalse((current / "linked/home-assistant_v2.db-wal").exists())
        with sqlite3.connect(current / "linked/home-assistant_v2.db") as restored:
            self.assertEqual(
                restored.execute("SELECT value FROM messages").fetchall(),
                [("committed WAL record",)],
            )
            self.assertEqual(
                restored.execute("PRAGMA integrity_check").fetchall(), [("ok",)]
            )
        self.assertIn(
            "linked/home-assistant_v2.db",
            json.loads((current / ".pi-services-export.json").read_text())["sqlite"],
        )

    def test_permitted_symlink_and_directory_cycle(self):
        (self.source / "shared").mkdir()
        (self.source / "shared/config.ini").write_text("shared-value")
        (self.source / "link.ini").symlink_to(self.source / "shared/config.ini")
        (self.source / "dns").mkdir()
        if Path("/etc/hosts").is_file():
            (self.source / "dns/hosts").symlink_to("/etc/hosts")

        current = self.prepare()
        self.assertEqual((current / "link.ini").read_text(), "shared-value")
        if Path("/etc/hosts").is_file():
            self.assertEqual(
                (current / "dns/hosts").read_bytes(), Path("/etc/hosts").read_bytes()
            )

        (self.source / "shared/loop").symlink_to(self.source / "shared")
        with self.assertRaisesRegex(ValueError, "directory link cycle"):
            self.prepare()

    def _create_jobs_db(self):
        connection = sqlite3.connect(self.source / "jobs.db")
        self.addCleanup(connection.close)
        connection.execute("PRAGMA journal_mode=WAL")
        connection.execute("PRAGMA wal_autocheckpoint=0")
        connection.execute(
            "CREATE TABLE companies (id INTEGER PRIMARY KEY, name TEXT NOT NULL)"
        )
        connection.execute(
            "CREATE TABLE applications ("
            "id INTEGER PRIMARY KEY, "
            "company_id INTEGER NOT NULL REFERENCES companies(id), "
            "role TEXT NOT NULL, "
            "status TEXT NOT NULL)"
        )
        connection.executemany(
            "INSERT INTO companies (id, name) VALUES (?, ?)",
            [(1, "Acme Corp"), (2, "Globex")],
        )
        connection.executemany(
            "INSERT INTO applications (id, company_id, role, status) "
            "VALUES (?, ?, ?, ?)",
            [
                (10, 1, "Platform Engineer", "interview"),
                (11, 2, "Site Reliability Engineer", "applied"),
            ],
        )
        connection.commit()
        return connection

    def _sha256(self, path):
        return hashlib.sha256(path.read_bytes()).hexdigest()

    def _integrity_check(self, path):
        with closing(
            sqlite3.connect(f"{path.as_uri()}?mode=ro", uri=True)
        ) as connection:
            return connection.execute("PRAGMA integrity_check").fetchall()

    def test_wal_export_restores_into_isolated_directory(self):
        self._create_jobs_db()
        self.assertTrue((self.source / "hass/home-assistant_v2.db-wal").is_file())
        self.assertTrue((self.source / "jobs.db-wal").is_file())

        current = self.prepare()
        self.assertTrue(current.is_symlink())
        self.assertFalse((current / "hass/home-assistant_v2.db-wal").exists())
        self.assertFalse((current / "hass/home-assistant_v2.db-shm").exists())
        self.assertFalse((current / "jobs.db-wal").exists())
        self.assertFalse((current / "jobs.db-shm").exists())
        self.assertEqual(
            json.loads((current / ".pi-services-export.json").read_text())["sqlite"],
            ["hass/home-assistant_v2.db", "jobs.db"],
        )

        restore = self.root / "restore"
        restore.mkdir()
        restored_hass = restore / "home-assistant_v2.db"
        restored_jobs = restore / "jobs.db"
        shutil.copy2(current / "hass/home-assistant_v2.db", restored_hass)
        shutil.copy2(current / "jobs.db", restored_jobs)

        self.assertEqual(
            sorted(p.name for p in restore.iterdir()),
            ["home-assistant_v2.db", "jobs.db"],
        )
        self.assertEqual(self._integrity_check(restored_hass), [("ok",)])
        self.assertEqual(self._integrity_check(restored_jobs), [("ok",)])

        with closing(
            sqlite3.connect(f"{restored_hass.as_uri()}?mode=ro", uri=True)
        ) as connection:
            self.assertEqual(
                connection.execute("SELECT value FROM messages").fetchall(),
                [("committed WAL record",)],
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

    def test_failed_snapshot_preserves_last_good_generation_byte_identically(self):
        jobs_conn = self._create_jobs_db()
        current = self.prepare()
        previous = current.resolve()
        exported_hass = current / "hass/home-assistant_v2.db"
        exported_jobs = current / "jobs.db"
        good_hass_sha = self._sha256(exported_hass)
        good_jobs_sha = self._sha256(exported_jobs)

        self.database.execute("INSERT INTO messages VALUES ('mutated WAL record')")
        self.database.commit()
        jobs_conn.execute(
            "INSERT INTO companies (id, name) VALUES (?, ?)", (3, "Initech")
        )
        jobs_conn.execute(
            "INSERT INTO applications (id, company_id, role, status) "
            "VALUES (?, ?, ?, ?)",
            (12, 3, "Staff Engineer", "offer"),
        )
        jobs_conn.commit()

        real_snapshot = export.snapshot_database
        snapshotted = []

        def failing_snapshot(source, destination):
            if source.name == "jobs.db":
                raise subprocess.CalledProcessError(1, ["sqlite3", source.name])
            real_snapshot(source, destination)
            snapshotted.append(source.name)

        with (
            patch.object(export, "snapshot_database", side_effect=failing_snapshot),
            self.assertRaises(subprocess.CalledProcessError),
        ):
            self.prepare()

        self.assertIn("home-assistant_v2.db", snapshotted)
        self.assertEqual((self.state / "current").resolve(), previous)
        self.assertEqual(list(self.state.glob("snapshot-*")), [previous])
        self.assertEqual(list(self.state.glob(".current-*")), [])
        self.assertEqual(self._sha256(exported_hass), good_hass_sha)
        self.assertEqual(self._sha256(exported_jobs), good_jobs_sha)
        self.assertEqual(self._integrity_check(exported_hass), [("ok",)])
        self.assertEqual(self._integrity_check(exported_jobs), [("ok",)])

        with closing(
            sqlite3.connect(f"{exported_hass.as_uri()}?mode=ro", uri=True)
        ) as connection:
            self.assertEqual(
                connection.execute("SELECT value FROM messages").fetchall(),
                [("committed WAL record",)],
            )

        with closing(
            sqlite3.connect(f"{exported_jobs.as_uri()}?mode=ro", uri=True)
        ) as connection:
            self.assertEqual(
                connection.execute(
                    "SELECT id, name FROM companies ORDER BY id"
                ).fetchall(),
                [(1, "Acme Corp"), (2, "Globex")],
            )

    def test_failed_publish_replace_preserves_last_good_generation_byte_identically(
        self,
    ):
        jobs_conn = self._create_jobs_db()
        current = self.prepare()
        previous = current.resolve()
        exported_hass = current / "hass/home-assistant_v2.db"
        exported_jobs = current / "jobs.db"
        good_hass_sha = self._sha256(exported_hass)
        good_jobs_sha = self._sha256(exported_jobs)

        jobs_conn.execute(
            "INSERT INTO companies (id, name) VALUES (?, ?)", (3, "Initech")
        )
        jobs_conn.commit()

        with (
            patch.object(
                export.os,
                "replace",
                side_effect=OSError("simulated atomic replace failure"),
            ),
            self.assertRaises(OSError),
        ):
            self.prepare()

        self.assertEqual((self.state / "current").resolve(), previous)
        self.assertEqual(list(self.state.glob("snapshot-*")), [previous])
        self.assertEqual(list(self.state.glob(".current-*")), [])
        self.assertEqual(self._sha256(exported_hass), good_hass_sha)
        self.assertEqual(self._sha256(exported_jobs), good_jobs_sha)
        self.assertEqual(self._integrity_check(exported_hass), [("ok",)])
        self.assertEqual(self._integrity_check(exported_jobs), [("ok",)])

        with closing(
            sqlite3.connect(f"{exported_jobs.as_uri()}?mode=ro", uri=True)
        ) as connection:
            self.assertEqual(
                connection.execute(
                    "SELECT id, name FROM companies ORDER BY id"
                ).fetchall(),
                [(1, "Acme Corp"), (2, "Globex")],
            )


if __name__ == "__main__":
    unittest.main()
