"""Exercise live service files and isolated per-job SQLite snapshots."""

import json
import os
from pathlib import Path
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from contextlib import closing
from unittest.mock import patch

import backup_tree as export


class ServicesExport(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.source = self.root / "services"
        self.state = self.root / "offsite"
        self.state.mkdir(mode=0o700)
        (self.source / "hass").mkdir(parents=True)
        self.database = sqlite3.connect(self.source / "hass/home-assistant_v2.db")
        self.addCleanup(self.database.close)
        self.database.execute("PRAGMA journal_mode=WAL")
        self.database.execute("CREATE TABLE messages(value TEXT)")
        self.database.execute("INSERT INTO messages VALUES ('committed WAL record')")
        self.database.commit()

    def prepare(self, runtime=None):
        export.prepare(
            self.source, runtime or self.state, ["hass/home-assistant_v2.db"]
        )

    def restic(self, *args, code=0):
        env = dict(
            os.environ,
            RESTIC_REPOSITORY=str(self.root / "repo"),
            RESTIC_PASSWORD="fixture",
        )
        result = subprocess.run(
            ["restic", "--no-cache", *args],
            cwd=self.root,
            env=env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, code, result.stderr)
        return result.stdout

    def upload(self, runtime):
        report = self.root / "report"
        report.write_text("unrelated fixture")
        result = self.restic(
            "backup",
            "--json",
            "--one-file-system",
            "--files-from-verbatim",
            runtime / "services.include",
            "--exclude-file",
            runtime / "services.exclude",
            report,
        )
        return json.loads(result.splitlines()[-1])["snapshot_id"]

    def test_unlink_during_scan_skips_only_transient_entries(self):
        transient = self.source / "session.tmp"
        transient.touch()
        real_open = export.open_child

        def unlink_before_open(parent, name, flags):
            if name == transient.name:
                transient.unlink()
            return real_open(parent, name, flags)

        with patch.object(export, "open_child", unlink_before_open):
            self.prepare()
            self.assertTrue(
                (self.state / "services/hass/home-assistant_v2.db").is_file()
            )
            transient.touch()
            with self.assertRaises(FileNotFoundError):
                export.copy_tree(self.source, self.root / "strict")
            transient = self.source / "hass/home-assistant_v2.db"
            self.database.close()
            retry = self.root / "retry"
            retry.mkdir()
            with self.assertRaisesRegex(ValueError, "missing required SQLite"):
                self.prepare(retry)

    def test_rejects_redirected_source(self):
        self.source.rename(self.root / "other")
        self.source.symlink_to("other")
        with self.assertRaises(OSError):
            self.prepare()
        self.assertEqual((self.state / "services.include").read_bytes(), b"")

    def test_missing_or_empty_required_database_even_with_another_snapshot(self):
        self.database.close()
        path = self.source / "hass/home-assistant_v2.db"
        path.rename(self.source / "other.db")
        for case in ["missing", "empty"]:
            runtime = self.root / case
            runtime.mkdir()
            with self.assertRaisesRegex(
                ValueError, "missing required SQLite snapshots"
            ):
                self.prepare(runtime)
            self.assertEqual((runtime / "services.include").read_bytes(), b"")
            path.touch()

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

    def test_restore_after_source_loss(self):
        self.restic("init")
        db = Path("hass/home-assistant_v2.db")
        nested = self.source / "config" / "nested"
        nested.mkdir(parents=True, mode=0o700)
        script = nested / "run me.sh"
        script.write_text("fixture")
        script.chmod(0o751)
        (nested / "empty").touch()
        special = "test[1]*?$HOME.db"
        with closing(sqlite3.connect(self.source / special)) as dbfile:
            dbfile.execute("CREATE TABLE sample(id)")
        (self.source / "test1-other.db").write_text("ordinary")
        (self.source / "alias").symlink_to(db)
        (self.source / "alias-wal").write_bytes(b"not a valid WAL")
        (self.source / "loop").symlink_to(".")
        (self.source / "outside").symlink_to("/missing-target")
        with (
            socket.socket(socket.AF_UNIX) as sock,
            closing(sqlite3.connect(self.source / "extensionless")) as jobs,
        ):
            sock.bind(str(self.source / "runtime.sock"))
            jobs.execute("PRAGMA journal_mode=WAL")
            jobs.execute("CREATE TABLE jobs(id INTEGER)")
            jobs.execute("INSERT INTO jobs VALUES (42)")
            jobs.commit()
            self.prepare()
            self.assertFalse((self.state / "services/config").exists())
            self.assertFalse((self.state / "services/alias").exists())
            self.database.execute("DELETE FROM messages")
            self.database.commit()
            self.database.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            # A second target cannot replace the first target's frozen database.
            other = self.root / "claro"
            other.mkdir()
            self.prepare(other)
            first = self.upload(self.state)
            second = self.upload(other)
        self.database.close()
        for directory in (self.source, self.state, other):
            shutil.rmtree(directory)
        for snapshot, runtime, expected in [
            (first, self.state, [("committed WAL record",)]),
            (second, other, []),
        ]:
            target = self.root / snapshot
            self.restic("restore", "--verify", snapshot, "--target", target)
            restored = target / self.root.relative_to("/")
            files = restored / "services"
            staged = restored / runtime.name / "services"
            executable = files / script.relative_to(self.source)
            self.assertEqual(executable.read_text(), "fixture")
            self.assertEqual(executable.stat().st_mode & 0o777, 0o751)
            self.assertEqual(executable.parent.stat().st_mode & 0o777, 0o700)
            self.assertEqual((executable.parent / "empty").read_bytes(), b"")
            self.assertEqual(os.readlink(files / "outside"), "/missing-target")
            self.assertEqual(os.readlink(files / "loop"), ".")
            self.assertTrue((staged / special).is_file())
            self.assertEqual((files / "test1-other.db").read_text(), "ordinary")
            for name in [
                special,
                db,
                "extensionless",
                "alias-wal",
                "runtime.sock",
                str(db) + "-shm",
                str(db) + "-wal",
                "extensionless-wal",
            ]:
                self.assertFalse((files / name).exists(), name)
            for name, query, rows in [
                (db, "SELECT value FROM messages", expected),
                ("extensionless", "SELECT id FROM jobs", [(42,)]),
            ]:
                os.replace(staged / name, files / name)
                with closing(sqlite3.connect(files / name)) as conn:
                    self.assertEqual(
                        conn.execute("PRAGMA integrity_check").fetchall(), [("ok",)]
                    )
                    self.assertEqual(conn.execute(query).fetchall(), rows)
            self.assertTrue((files / "alias").samefile(files / db))

    def test_failed_export_omits_partial_tree_and_preserves_other_sources(self):
        self.restic("init")
        broken = self.source / "jobs.db"
        broken.write_bytes(export.SQLITE_HEADER + b"invalid database" * 20)
        with self.assertRaises(subprocess.CalledProcessError):
            self.prepare()
        failed = self.upload(self.state)
        self.assertEqual(
            self.restic("dump", failed, str(self.root / "report")), "unrelated fixture"
        )
        self.assertNotIn("/services/", self.restic("ls", failed))
        broken.unlink()
        retry = self.root / "retry"
        retry.mkdir()
        self.prepare(retry)
        self.assertIn(
            "/services/hass/home-assistant_v2.db", self.restic("ls", self.upload(retry))
        )

    def test_failed_publish_never_selects_incomplete_sources(self):
        with patch.object(export.os, "replace", side_effect=OSError("no space")):
            with self.assertRaisesRegex(OSError, "no space"):
                self.prepare()
        self.assertEqual((self.state / "services.include").read_bytes(), b"")

    def test_wal_without_shared_memory(self):
        source = self.source / "hass/home-assistant_v2.db"
        for suffix in ("", "-wal"):
            shutil.copyfile(str(source) + suffix, self.source / ("stopped.db" + suffix))
        self.prepare()
        with closing(sqlite3.connect(self.state / "services/stopped.db")) as db:
            self.assertEqual(
                db.execute("SELECT value FROM messages").fetchone(),
                ("committed WAL record",),
            )

    def test_database_name_cannot_inject_exclusions(self):
        with closing(sqlite3.connect(self.source / "bad\n*")) as db:
            db.execute("CREATE TABLE test(id)")
        with self.assertRaisesRegex(ValueError, "unsafe Restic"):
            self.prepare()
        self.assertEqual((self.state / "services.include").read_bytes(), b"")


if __name__ == "__main__":
    unittest.main()
