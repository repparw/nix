"""Exercise live service files and isolated per-job SQLite snapshots."""

import json
import os
from pathlib import Path
import shutil
import socket
import sqlite3
import subprocess
import signal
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
        (self.source / "hass").mkdir(parents=True)
        self.db = Path("hass/home-assistant_v2.db")
        self.database = sqlite3.connect(self.source / self.db)
        self.addCleanup(self.database.close)
        self.database.executescript("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE messages(value TEXT);
            INSERT INTO messages VALUES ('committed WAL record');
        """)

    def prepare(self):
        self.state = Path(tempfile.mkdtemp(dir=self.root))
        try:
            export.prepare(self.source, self.state, [self.db])
        except Exception:
            self.assertEqual((self.state / "services.include").read_bytes(), b"")
            raise

    def restic(self, *args):
        return subprocess.check_output(
            ["restic", "--no-cache", "-r", "repo", *args],
            cwd=self.root,
            env=dict(os.environ, RESTIC_PASSWORD="fixture"),
            text=True,
        )

    def upload(self):
        report = self.root / "report"
        report.write_text("unrelated fixture")
        result = self.restic(
            "backup",
            "--json",
            "--one-file-system",
            "--exclude-file",
            os.environ["RESTIC_EXCLUDES"],
            "--files-from-verbatim",
            self.state / "services.include",
            "--exclude-file",
            self.state / "services.exclude",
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
            self.assertTrue((self.state / "services" / self.db).is_file())
            transient.touch()
            with self.assertRaises(FileNotFoundError):
                export.copy_tree(self.source, self.root / "strict")
            transient = self.source / self.db
            self.database.close()
            with self.assertRaisesRegex(ValueError, "missing required SQLite"):
                self.prepare()

    def test_rejects_redirected_source(self):
        self.source.rename(self.root / "other")
        self.source.symlink_to("other")
        with self.assertRaises(OSError):
            self.prepare()

    def test_missing_or_empty_required_database_even_with_another_snapshot(self):
        self.database.close()
        path = self.source / self.db
        path.rename(self.source / "other.db")
        for case in ["missing", "empty"]:
            with (
                self.subTest(case),
                self.assertRaisesRegex(ValueError, "missing required SQLite"),
            ):
                self.prepare()
            path.touch()

    def test_nonregular_replacement_does_not_block_reader(self):
        fifo = self.source / "replacement"
        os.mkfifo(fifo)
        # A blocking open must fail the test instead of hanging the suite.
        signal.alarm(3)
        try:
            with self.assertRaisesRegex(ValueError, "file type changed"):
                export.secure_open(fifo, os.O_RDONLY)
        finally:
            signal.alarm(0)

    def verify(self, snapshot):
        listing = self.restic(
            "ls",
            "--json",
            "--recursive",
            snapshot,
            self.source,
            self.state,
        )
        export.verify(self.source, self.state, listing.splitlines())

    def test_database_created_during_capture_blocks_promotion(self):
        self.restic("init")
        self.prepare()
        with closing(sqlite3.connect(self.source / "late")) as late:
            late.executescript("PRAGMA journal_mode=WAL; CREATE TABLE jobs(id);")
            snapshot = self.upload()
            with self.assertRaisesRegex(ValueError, "unstaged SQLite"):
                self.verify(snapshot)
        (self.source / "late").unlink()
        with self.assertRaises(FileNotFoundError):
            self.verify(snapshot)
        with self.assertRaisesRegex(ValueError, "missing archived SQLite"):
            export.verify(self.source, self.state, [])

    def test_restore_after_source_loss(self):
        self.restic("init")
        cache = Path("browser/GPUCache/index.db")
        (self.source / cache).parent.mkdir(parents=True)
        with closing(sqlite3.connect(self.source / cache)) as db:
            db.execute("CREATE TABLE cache(id)")
        with tempfile.TemporaryDirectory(dir=self.root) as stage:
            with self.assertRaisesRegex(ValueError, "missing required SQLite"):
                export.prepare(self.source, Path(stage), [cache])
        db = self.db
        # Retired services still have private databases and ordinary workspace files.
        retired = Path("hermes/.hermes/extensionless")
        (self.source / retired.parent).mkdir(parents=True, mode=0o700)
        workspace = self.source / "hermes/workspace"
        workspace.mkdir()
        script = workspace / "run me.sh"
        script.write_text("fixture")
        script.chmod(0o751)
        (workspace / "empty").touch()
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
            closing(sqlite3.connect(self.source / retired)) as jobs,
        ):
            sock.bind(str(self.source / "runtime.sock"))
            jobs.execute("PRAGMA journal_mode=WAL")
            jobs.execute("CREATE TABLE jobs(id INTEGER)")
            jobs.execute("INSERT INTO jobs VALUES (42)")
            jobs.commit()
            self.assertGreater((self.source / f"{retired}-wal").stat().st_size, 0)
            self.prepare()
            self.assertFalse((self.state / "services" / cache).exists())
            self.assertFalse((self.state / "services/hermes/workspace").exists())
            self.assertFalse((self.state / "services/alias").exists())
            self.database.execute("DELETE FROM messages")
            self.database.commit()
            self.database.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            snapshot = self.upload()
            self.verify(snapshot)
            home = self.state / "home"
            home.mkdir()
            staged = home / "state.sqlite"
            staged.touch()
            with self.assertRaisesRegex(ValueError, "home/state.sqlite"):
                self.verify(snapshot)
            staged.unlink()
            (self.state / "services" / db).write_bytes(b"wrong size")
            with self.assertRaisesRegex(ValueError, "size mismatch"):
                self.verify(snapshot)
        self.database.close()
        shutil.rmtree(self.source)
        shutil.rmtree(self.state)
        target = self.root / snapshot
        self.restic("restore", "--verify", snapshot, "--target", target)
        restored = target / self.root.relative_to("/")
        files = restored / "services"
        staged = restored / self.state.name / "services"
        self.assertFalse((files / cache).exists())
        executable = files / script.relative_to(self.source)
        self.assertEqual(executable.read_text(), "fixture")
        self.assertEqual(executable.stat().st_mode & 0o777, 0o751)
        self.assertEqual((files / retired.parent).stat().st_mode & 0o777, 0o700)
        self.assertEqual((executable.parent / "empty").read_bytes(), b"")
        self.assertEqual(os.readlink(files / "outside"), "/missing-target")
        self.assertEqual(os.readlink(files / "loop"), ".")
        self.assertTrue((staged / special).is_file())
        self.assertEqual((files / "test1-other.db").read_text(), "ordinary")
        for name in (special, db, retired, "alias-wal", "runtime.sock"):
            self.assertFalse((files / name).exists(), name)
        for suffix in ("-wal", "-shm", "-journal"):
            self.assertFalse(list(files.rglob("*" + suffix)))
        for name, query, rows in [
            (db, "SELECT value FROM messages", [("committed WAL record",)]),
            (retired, "SELECT id FROM jobs", [(42,)]),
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
        failed = self.upload()
        self.assertEqual(
            self.restic("dump", failed, str(self.root / "report")), "unrelated fixture"
        )
        self.assertNotIn("/services/", self.restic("ls", failed))
        broken.unlink()
        self.prepare()
        self.assertIn(
            "/services/hass/home-assistant_v2.db", self.restic("ls", self.upload())
        )

    def test_failed_publish_never_selects_incomplete_sources(self):
        with (
            patch.object(export.os, "replace", side_effect=OSError("no space")),
            self.assertRaisesRegex(OSError, "no space"),
        ):
            self.prepare()

    def test_wal_without_shared_memory(self):
        source = self.source / self.db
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


if __name__ == "__main__":
    unittest.main()
