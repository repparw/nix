"""Exercise SQLite snapshots, publication and recovery of a service tree."""

import json
import os
from pathlib import Path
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
        self.state = self.root / "export"
        (self.source / "hass").mkdir(parents=True)
        self.database = sqlite3.connect(self.source / "hass/home-assistant_v2.db")
        self.addCleanup(self.database.close)
        self.database.execute("PRAGMA journal_mode=WAL")
        self.database.execute("CREATE TABLE messages(value TEXT)")
        self.database.execute("INSERT INTO messages VALUES ('committed WAL record')")
        self.database.commit()

    def prepare(self):
        export.prepare(
            self.source,
            self.state,
            ["hass/home-assistant_v2.db"],
        )
        return self.state / "current/services"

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
        self.assertEqual(self.state.stat().st_mode & 0o777, 0o700)
        self.assertTrue((current / "dns/listener.conf").is_symlink())
        for directory in ["hermes", "pihole", "hass-nixos-trial"]:
            path = current / directory / "private.conf"
            self.assertEqual(path.read_text(), "fixture")
            self.assertEqual(
                path.stat().st_mode,
                (self.source / directory / "private.conf").stat().st_mode,
            )
            self.assertEqual(path.parent.stat().st_mode & 0o777, 0o700)
        self.assertEqual((self.source / "hermes").stat().st_mode, source_mode)
        self.assertEqual(
            json.loads((current.parent / "manifest.json").read_text())["sqlite"],
            ["services/hass/home-assistant_v2.db"],
        )

    def test_rejects_redirected_source(self):
        previous = self.prepare().resolve()
        self.source.rename(self.root / "other")
        self.source.symlink_to("other")
        with self.assertRaises(OSError):
            self.prepare()
        self.assertEqual((self.state / "current/services").resolve(), previous)

    def test_missing_active_database_preserves_previous_export(self):
        previous = self.prepare().resolve()
        self.database.close()
        (self.source / "hass/home-assistant_v2.db").unlink()
        with self.assertRaisesRegex(ValueError, "missing required SQLite snapshots"):
            self.prepare()
        self.assertEqual((self.state / "current/services").resolve(), previous)

    def test_invalid_active_database_cannot_hide_behind_another_snapshot(self):
        previous = self.prepare().resolve()
        self.database.close()
        (self.source / "hass/home-assistant_v2.db").rename(self.source / "other.db")
        (self.source / "hass/home-assistant_v2.db").write_bytes(b"")
        with self.assertRaisesRegex(ValueError, "missing required SQLite snapshots"):
            self.prepare()
        self.assertEqual((self.state / "current/services").resolve(), previous)
        self.assertEqual(list(self.state.glob("snapshot-*/services")), [previous])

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

    def test_prepare_preserves_nested_file_contents_and_mode(self):
        nested = self.source / "app" / "level1" / "level2"
        nested.mkdir(parents=True)
        (nested / "empty.txt").write_bytes(b"")
        (nested / "short.txt").write_bytes(b"short")
        (nested / "regular.txt").write_bytes(b"0123456789abcdef-rest")
        executable = nested / "run.sh"
        executable.write_bytes(b"#!/bin/sh\necho ok\n")
        executable.chmod(0o755)

        current = self.prepare()
        self.assertEqual((current / "app/level1/level2/empty.txt").read_bytes(), b"")
        self.assertEqual(
            (current / "app/level1/level2/short.txt").read_bytes(), b"short"
        )
        self.assertEqual(
            (current / "app/level1/level2/regular.txt").read_bytes(),
            b"0123456789abcdef-rest",
        )
        self.assertEqual(
            (current / "app/level1/level2/run.sh").stat().st_mode & 0o777, 0o755
        )

    def test_only_unchanged_private_files_share_space_during_publication(self):
        data = self.source / "data"
        data.write_bytes(b"original")
        staged = self.prepare() / "data"
        first = staged.stat()
        self.assertFalse(staged.samefile(data))
        self.prepare()
        self.assertTrue(os.path.samestat(first, staged.stat()))

        data.write_bytes(b"modified")
        os.utime(data, ns=(first.st_atime_ns, first.st_mtime_ns))
        with patch.object(export.os, "replace", side_effect=OSError("publish failed")):
            with self.assertRaises(OSError):
                self.prepare()
        self.assertEqual(staged.read_bytes(), b"original")
        self.prepare()
        self.assertEqual(staged.read_bytes(), b"modified")
        self.assertFalse(staged.samefile(data))

    def test_regular_wal_beside_symlinked_database_is_not_published(self):
        linked = self.source / "linked"
        linked.mkdir()
        (linked / "home-assistant_v2.db").symlink_to("../hass/home-assistant_v2.db")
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

    def test_links_are_copied_without_reading_targets_and_sockets_are_skipped(self):
        (self.source / "loop").symlink_to(".")
        (self.source / "outside").symlink_to("/etc/hosts")
        with socket.socket(socket.AF_UNIX) as sock:
            sock.bind(str(self.source / "runtime.sock"))
            current = self.prepare()
        self.assertEqual(os.readlink(current / "outside"), "/etc/hosts")
        self.assertEqual(os.readlink(current / "loop"), ".")
        self.assertFalse((current / "runtime.sock").exists())

    def test_restore_wal_databases_without_source_sidecars(self):
        cache = Path("browser/GPUCache/index.db")
        (self.source / cache).parent.mkdir(parents=True)
        with closing(sqlite3.connect(self.source / cache)) as db:
            db.execute("CREATE TABLE cache(id)")
        with self.assertRaisesRegex(ValueError, "missing required SQLite"):
            export.prepare(self.source, self.root / "required", [cache])
        with closing(sqlite3.connect(self.source / "jobs.db")) as jobs:
            jobs.execute("PRAGMA journal_mode=WAL")
            jobs.execute("CREATE TABLE jobs(id INTEGER PRIMARY KEY)")
            jobs.execute("INSERT INTO jobs VALUES (42)")
            jobs.commit()
            self.assertGreater((self.source / "jobs.db-wal").stat().st_size, 0)
            current = self.prepare()

        self.assertFalse((current / cache).exists())
        databases = json.loads((current.parent / "manifest.json").read_text())["sqlite"]
        self.assertCountEqual(
            databases, ["services/hass/home-assistant_v2.db", "services/jobs.db"]
        )
        restore = self.root / "restore"
        env = dict(
            os.environ,
            RESTIC_REPOSITORY=str(self.root / "repo"),
            RESTIC_PASSWORD="fixture",
        )

        def restic(*args):
            subprocess.run(
                ["restic", "--no-cache", *args], cwd=current, env=env, check=True
            )

        restic("init")
        restic("backup", "--exclude-file", os.environ["RESTIC_EXCLUDES"], ".")
        restic("restore", "--verify", "latest", "--target", restore)
        for name, query, expected in [
            ("jobs.db", "SELECT id FROM jobs", 42),
            (
                "hass/home-assistant_v2.db",
                "SELECT value FROM messages",
                "committed WAL record",
            ),
        ]:
            for suffix in ("-wal", "-shm"):
                self.assertFalse((current / (name + suffix)).exists())
            with closing(sqlite3.connect(restore / name)) as db:
                self.assertEqual(
                    db.execute("PRAGMA integrity_check").fetchall(), [("ok",)]
                )
                self.assertEqual(db.execute(query).fetchall(), [(expected,)])

    def test_snapshot_and_publish_failures_preserve_last_good_bytes(self):
        previous = self.prepare().resolve()
        saved = previous / "hass/home-assistant_v2.db"
        original = saved.read_bytes()
        self.database.execute("INSERT INTO messages VALUES ('new record')")
        self.database.commit()

        # Sorted after hass, so the new Home Assistant snapshot is already staged.
        broken = self.source / "jobs.db"
        broken.write_bytes(export.SQLITE_HEADER + b"invalid database" * 20)
        with self.assertRaises(subprocess.CalledProcessError):
            self.prepare()
        self.assert_preserved(previous, saved, original)

        broken.unlink()
        real_replace = export.os.replace

        def fail_publish(src, dst, *args, **kwargs):
            if Path(dst) == self.state / "current":
                raise OSError("publish failed")
            return real_replace(src, dst, *args, **kwargs)

        with patch.object(export.os, "replace", side_effect=fail_publish):
            with self.assertRaisesRegex(OSError, "publish failed"):
                self.prepare()
        self.assert_preserved(previous, saved, original)

    def assert_preserved(self, previous, saved, original):
        self.assertEqual((self.state / "current/services").resolve(), previous)
        self.assertEqual(list(self.state.glob("snapshot-*/services")), [previous])
        self.assertEqual(list(self.state.glob(".current-*")), [])
        self.assertEqual(saved.read_bytes(), original)

    def test_retry_reclaims_abandoned_incomplete_staging(self):
        previous = self.prepare().resolve()
        saved = previous / "hass/home-assistant_v2.db"
        original = saved.read_bytes()

        abandoned = self.state / "snapshot-abandoned"
        (abandoned / "services").mkdir(parents=True)
        (abandoned / "services/partial.bin").write_bytes(b"partial-payload")
        (self.state / ".current-snapshot-abandoned").symlink_to(abandoned.name)

        recovery = self.state / "snapshot-recovery"
        (recovery / "services").mkdir(parents=True)
        (recovery / "manifest.json").write_text('{"sqlite": []}\n')

        broken = self.source / "jobs.db"
        broken.write_bytes(export.SQLITE_HEADER + b"invalid database" * 20)
        with self.assertRaises(subprocess.CalledProcessError):
            self.prepare()
        self.assertEqual((self.state / "current/services").resolve(), previous)
        self.assertEqual(saved.read_bytes(), original)
        self.assertEqual(
            set(self.state.glob("snapshot-*")), {previous.parent, recovery}
        )
        self.assertEqual(list(self.state.glob(".current-*")), [])
        self.assertTrue((recovery / "manifest.json").is_file())

        broken.unlink()
        abandoned_retry = self.state / "snapshot-abandoned-retry"
        (abandoned_retry / "services").mkdir(parents=True)
        (abandoned_retry / "services/partial.bin").write_bytes(b"partial-payload")

        current = self.prepare().resolve()
        self.assertNotEqual(current, previous)
        self.assertEqual(set(self.state.glob("snapshot-*")), {current.parent, recovery})
        self.assertEqual(list(self.state.glob(".current-*")), [])
        self.assertTrue((recovery / "manifest.json").is_file())


if __name__ == "__main__":
    unittest.main()
