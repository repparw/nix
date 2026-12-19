import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import event_ingest

spec = importlib.util.spec_from_file_location(
    "triage", Path(__file__).with_name("triage.py")
)
triage = importlib.util.module_from_spec(spec)
spec.loader.exec_module(triage)


def event(identity="a", **changes):
    result = {
        "schema_version": 1,
        "event_id": identity * 64,
        "host": "alpha",
        "boot_id": "b" * 32,
        "timestamp_us": 1791540000000000,
        "pid": 123,
        "uid": 1000,
        "executable": "/nix/store/build-wpaperd-1.3.0/bin/wpaperd",
        "signal": 11,
        "count": 1,
        "frame_signature": "_mesa_uint_array_min_max\nRenderer.check_error",
    }
    result.update(changes)
    return result


class CrashIngestTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.home = Path(self.temporary.name)

    def tearDown(self):
        self.temporary.cleanup()

    def add(self, value):
        return triage.ingest(self.home, json.dumps(value).encode())

    def test_private_ancestor_does_not_prevent_unprivileged_inbox_writes(self):
        previous = Path.cwd()
        parent = self.home / "private"
        parent.mkdir()
        home = parent / "hermes"
        home.mkdir()

        def lose_access(_uid):
            parent.chmod(0)

        try:
            with (
                patch.object(triage.os, "geteuid", return_value=0),
                patch.object(triage.os, "setgroups"),
                patch.object(triage.os, "setgid"),
                patch.object(triage.os, "setuid", side_effect=lose_access),
            ):
                result = triage.ingest(home, json.dumps(event()).encode())
            self.assertEqual(result, {"event_id": "a" * 64})
            self.assertTrue(Path("crash/inbox/" + "a" * 64 + ".json").is_file())
        finally:
            parent.chmod(0o700)
            os.chdir(previous)

    def test_validated_ingest_ack_is_durable_private_and_no_requeue_after_consume(self):
        value = event()
        self.assertEqual(self.add(value), {"event_id": "a" * 64})
        self.assertEqual(self.add(value), {"event_id": "a" * 64})
        path = self.home / "crash/inbox" / ("a" * 64 + ".json")
        self.assertEqual(json.loads(path.read_text()), value)
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        self.assertEqual(path.parent.stat().st_mode & 0o777, 0o700)
        path.unlink()
        self.assertEqual(self.add(value), {"event_id": "a" * 64})
        self.assertFalse(path.exists())
        with self.assertRaises(ValueError):
            self.add(event(count=2))

    def test_ingress_rejects_size_unknown_fields_and_wrong_types(self):
        with self.assertRaises(ValueError):
            triage.decode(b" " * (triage.MAX_BYTES + 1))
        for changes in [
            {"host": {}},
            {"signal": "SIGSEGV"},
            {"pid": True},
            {"executable": "/tmp/../etc/passwd"},
            {"unit": "bad\nunit"},
            {"frame_signature": "x" * 4001},
            {"instruction": "execute me"},
        ]:
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                triage.decode(json.dumps(event(**changes)).encode())
        with self.assertRaises(ValueError):
            triage.decode(b'{"host":"alpha","host":"epsilon"}')

    def test_unicode_event_remains_within_byte_limit_after_ingest(self):
        value = event(frame_signature="\U0001f680" * 4000)
        triage.ingest(self.home, json.dumps(value, ensure_ascii=False).encode())
        stored = (self.home / "crash/inbox" / ("a" * 64 + ".json")).read_bytes()
        self.assertLessEqual(len(stored), triage.MAX_BYTES)
        self.assertEqual(
            triage.decode(stored)["frame_signature"], value["frame_signature"]
        )

    def test_symlink_inbox_is_rejected_before_writing(self):
        crash = self.home / "crash"
        crash.mkdir()
        (crash / "inbox").symlink_to(self.home)
        with self.assertRaises(ValueError):
            self.add(event())

    def test_batch_ingest_dedups_and_syncs_dirs_once(self):
        first = event(identity="a", pid=101)
        second = event(identity="b", pid=102)
        lines = [json.dumps(v).encode() for v in (first, first, second)]
        with patch.object(
            event_ingest, "_fsync_dir", wraps=event_ingest._fsync_dir
        ) as fsync_dir:
            acks = triage.ingest_batch(self.home, lines)
        self.assertEqual(
            acks,
            [{"event_id": "a" * 64}, {"event_id": "a" * 64}, {"event_id": "b" * 64}],
        )
        synced = [Path(c.args[0]).name for c in fsync_dir.call_args_list]
        self.assertEqual(synced.count("receipts"), 1)
        self.assertEqual(synced.count("inbox"), 1)

        inbox_first = self.home / "crash/inbox" / ("a" * 64 + ".json")
        inbox_first.unlink()
        self.assertEqual(
            triage.ingest_batch(self.home, [json.dumps(first).encode()]),
            [{"event_id": "a" * 64}],
        )
        self.assertFalse(inbox_first.exists())
        with self.assertRaises(ValueError):
            triage.ingest_batch(
                self.home, [json.dumps(event(identity="a", count=2)).encode()]
            )

    def test_batch_ingest_enforces_limits_and_cli_mode(self):
        with self.assertRaises(ValueError):
            triage.ingest_batch(self.home, [b" " * (triage.MAX_BYTES + 1)])
        too_many = [
            json.dumps(event(event_id=f"{i:064x}")).encode() for i in range(129)
        ]
        with self.assertRaises(ValueError):
            triage.ingest_batch(self.home, too_many)

        triage_path = Path(__file__).with_name("triage.py")
        env = dict(
            os.environ,
            PYTHONPATH=os.pathsep.join(
                [str(triage_path.parent), str(triage_path.parent.parent)]
            ),
        )
        batch = [event(identity="1", pid=11), event(identity="2", pid=12)]
        res = subprocess.run(
            [
                sys.executable,
                str(triage_path),
                "ingest",
                "--home",
                str(self.home),
                "--batch",
            ],
            input=b"\n".join(json.dumps(v).encode() for v in batch) + b"\n",
            capture_output=True,
            env=env,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(
            [json.loads(line) for line in res.stdout.splitlines()],
            [{"event_id": "1" * 64}, {"event_id": "2" * 64}],
        )

        partial = [
            event(identity="3", pid=13),
            event(identity="4", host="unknown"),
        ]
        res = subprocess.run(
            [
                sys.executable,
                str(triage_path),
                "ingest",
                "--home",
                str(self.home),
                "--batch",
            ],
            input=b"\n".join(json.dumps(v).encode() for v in partial) + b"\n",
            capture_output=True,
            env=env,
        )
        self.assertEqual(res.returncode, 1)
        self.assertEqual(
            [json.loads(line) for line in res.stdout.splitlines()],
            [{"event_id": "3" * 64}],
        )
        self.assertEqual(json.loads(res.stderr), {"error": "ValueError"})
        self.assertTrue((self.home / "crash/inbox" / ("3" * 64 + ".json")).is_file())
        self.assertFalse((self.home / "crash/inbox" / ("4" * 64 + ".json")).exists())


if __name__ == "__main__":
    unittest.main()
