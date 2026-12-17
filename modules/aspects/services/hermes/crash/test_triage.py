import importlib.util
import io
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

    def test_batch_ingest_stores_multiple_events_with_single_priv_drop_and_dir_syncs(
        self,
    ):
        first = event(identity="a", pid=101)
        second = event(identity="b", pid=102)
        third = event(identity="c", pid=103)
        payload = io.BytesIO(
            b"\n".join(json.dumps(v).encode() for v in (first, second, third)) + b"\n"
        )
        emitted = []
        previous = Path.cwd()
        try:
            with (
                patch.object(triage.os, "geteuid", return_value=0),
                patch.object(triage.os, "setgroups") as setgroups,
                patch.object(triage.os, "setgid") as setgid,
                patch.object(triage.os, "setuid") as setuid,
                patch.object(
                    event_ingest, "_fsync_dir", wraps=event_ingest._fsync_dir
                ) as fsync_dir,
            ):
                acks = triage.ingest_batch(self.home, payload, on_ack=emitted.append)
        finally:
            os.chdir(previous)

        expected = [
            {"event_id": "a" * 64},
            {"event_id": "b" * 64},
            {"event_id": "c" * 64},
        ]
        self.assertEqual(acks, expected)
        self.assertEqual(emitted, expected)
        self.assertEqual(setgroups.call_count, 1)
        self.assertEqual(setgid.call_count, 1)
        self.assertEqual(setuid.call_count, 1)
        inbox = self.home / "crash/inbox"
        receipts = self.home / "crash/receipts"
        for value in (first, second, third):
            stored = inbox / (value["event_id"] + ".json")
            self.assertEqual(json.loads(stored.read_text()), value)
            self.assertTrue((receipts / stored.name).is_file())
        synced_names = [Path(call.args[0]).name for call in fsync_dir.call_args_list]
        self.assertEqual(synced_names.count("receipts"), 1)
        self.assertEqual(synced_names.count("inbox"), 1)

    def test_batch_deduplicates_replays_and_rejects_collisions(self):
        first = event(identity="a", pid=101)
        second = event(identity="b", pid=102)
        acks = triage.ingest_batch(
            self.home,
            [json.dumps(first).encode(), json.dumps(first).encode()],
        )
        self.assertEqual(acks, [{"event_id": "a" * 64}, {"event_id": "a" * 64}])
        inbox_first = self.home / "crash/inbox" / ("a" * 64 + ".json")
        inbox_first.unlink()

        # Replaying after consume still ACKs without requeuing.
        acks = triage.ingest_batch(self.home, [json.dumps(first).encode()])
        self.assertEqual(acks, [{"event_id": "a" * 64}])
        self.assertFalse(inbox_first.exists())

        # Collision mid-batch ACKs earlier durable events and raises ValueError.
        emitted = []
        colliding = event(identity="a", pid=101, count=2)
        with self.assertRaises(ValueError):
            triage.ingest_batch(
                self.home,
                [json.dumps(second).encode(), json.dumps(colliding).encode()],
                on_ack=emitted.append,
            )
        self.assertEqual(emitted, [{"event_id": "b" * 64}])
        self.assertTrue((self.home / "crash/inbox" / ("b" * 64 + ".json")).is_file())

    def test_batch_enforces_max_bytes_and_hard_batch_cap(self):
        oversized = io.BytesIO(b" " * (triage.MAX_BYTES + 1) + b"\n")
        with self.assertRaises(ValueError):
            triage.ingest_batch(self.home, oversized)

        lines = [
            json.dumps(event(identity=f"{i:064x}"[0:1], event_id=f"{i:064x}")).encode()
            for i in range(129)
        ]
        emitted = []
        with self.assertRaises(ValueError):
            triage.ingest_batch(self.home, lines, on_ack=emitted.append)
        self.assertEqual(len(emitted), 128)

    def test_batch_rejects_symlink_inbox(self):
        crash = self.home / "crash"
        crash.mkdir()
        (crash / "inbox").symlink_to(self.home)
        with self.assertRaises(ValueError):
            triage.ingest_batch(self.home, [json.dumps(event()).encode()])

    def test_cli_single_event_and_batch_modes(self):
        triage_path = Path(__file__).with_name("triage.py")
        env = dict(os.environ)
        env["PYTHONPATH"] = os.pathsep.join(
            [
                str(Path(__file__).resolve().parent),
                str(Path(__file__).resolve().parent.parent),
            ]
        )

        single = event(identity="1", pid=11)
        single_res = subprocess.run(
            [sys.executable, str(triage_path), "ingest", "--home", str(self.home)],
            input=json.dumps(single).encode(),
            capture_output=True,
            env=env,
        )
        self.assertEqual(single_res.returncode, 0, single_res.stderr)
        self.assertEqual(json.loads(single_res.stdout), {"event_id": "1" * 64})

        batch_events = [event(identity="2", pid=12), event(identity="3", pid=13)]
        batch_res = subprocess.run(
            [
                sys.executable,
                str(triage_path),
                "ingest",
                "--home",
                str(self.home),
                "--batch",
            ],
            input=b"\n".join(json.dumps(v).encode() for v in batch_events) + b"\n",
            capture_output=True,
            env=env,
        )
        self.assertEqual(batch_res.returncode, 0, batch_res.stderr)
        ack_lines = [json.loads(line) for line in batch_res.stdout.splitlines()]
        self.assertEqual(ack_lines, [{"event_id": "2" * 64}, {"event_id": "3" * 64}])


if __name__ == "__main__":
    unittest.main()
