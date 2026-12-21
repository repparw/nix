"""Exercise private exports and rsync's source-error deletion guard."""

import importlib.util
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("export", sys.argv.pop(1))
export = importlib.util.module_from_spec(spec)
spec.loader.exec_module(export)

backup_exports_path = (
    sys.argv.pop(1)
    if len(sys.argv) > 1 and not sys.argv[1].startswith("-")
    else str(Path(export.__file__).with_name("prepare-backup-exports.py"))
)
backup_spec = importlib.util.spec_from_file_location(
    "backup_exports", backup_exports_path
)
backup_exports = importlib.util.module_from_spec(backup_spec)
backup_spec.loader.exec_module(backup_exports)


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

    def run_pi_backup_export(self, run_exporter):
        report_path = self.root / "offsite.json"
        declarations = {
            "pi-services": {
                "unit": "pi-services-backup.service",
                "machine": None,
                "statusFile": str(self.state / "current/.pi-services-export.json"),
            }
        }
        caught = []
        real_run = subprocess.run

        def fake_systemctl(cmd, *args, **kwargs):
            if cmd[0] != "systemctl":
                return real_run(cmd, *args, **kwargs)
            try:
                run_exporter()
            except Exception as error:
                caught.append(error)
                raise subprocess.CalledProcessError(1, cmd) from error

        with patch.object(backup_exports.subprocess, "run", side_effect=fake_systemctl):
            backup_exports.prepare(declarations, report_path)
        return json.loads(report_path.read_text()), report_path, caught

    def test_real_exporter_and_backup_check_accept_valid_manifest(self):
        report, report_path, caught = self.run_pi_backup_export(self.prepare)
        self.assertEqual(caught, [])
        self.assertEqual(report["status"], "complete")
        self.assertEqual(report["exports"]["pi-services"]["status"], "complete")
        backup_exports.check(report_path)

    def test_missing_listed_database_preserves_previous_generation_and_blocks_retention(
        self,
    ):
        previous = self.prepare().resolve()
        with patch.object(
            export, "snapshot_database", side_effect=lambda source, dest: None
        ):
            report, report_path, caught = self.run_pi_backup_export(self.prepare)
        self.assertEqual(len(caught), 1)
        self.assertIsInstance(caught[0], ValueError)
        self.assertIn("export manifest database missing or empty", str(caught[0]))
        self.assertEqual((self.state / "current").resolve(), previous)
        self.assertEqual(list(self.state.glob("snapshot-*")), [previous])
        self.assertEqual(report["status"], "incomplete")
        self.assertEqual(report["exports"]["pi-services"]["status"], "failed")
        with self.assertRaises(SystemExit):
            backup_exports.check(report_path)

    def test_empty_listed_database_preserves_previous_generation_and_blocks_retention(
        self,
    ):
        previous = self.prepare().resolve()
        with patch.object(
            export,
            "snapshot_database",
            side_effect=lambda source, dest: dest.write_bytes(b""),
        ):
            report, report_path, caught = self.run_pi_backup_export(self.prepare)
        self.assertEqual(len(caught), 1)
        self.assertIsInstance(caught[0], ValueError)
        self.assertIn("export manifest database missing or empty", str(caught[0]))
        self.assertEqual((self.state / "current").resolve(), previous)
        self.assertEqual(list(self.state.glob("snapshot-*")), [previous])
        self.assertEqual(report["status"], "incomplete")
        self.assertEqual(report["exports"]["pi-services"]["status"], "failed")
        with self.assertRaises(SystemExit):
            backup_exports.check(report_path)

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


if __name__ == "__main__":
    unittest.main()
