import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import collector

ENTRY = dict(
    COREDUMP_EXE="/nix/store/build-wpaperd/bin/wpaperd",
    COREDUMP_SIGNAL="11",
    COREDUMP_PID="42",
    COREDUMP_UID="1000",
    COREDUMP_TIMESTAMP="1791578336000000",
    _BOOT_ID="a" * 32,
    COREDUMP_USER_UNIT="wpaperd.service",
    __CURSOR="cursor1",
)


class CollectorTests(unittest.TestCase):
    def test_occurrence_identity_and_stable_frames(self):
        first = collector.event_from(ENTRY, "alpha", "")
        other = collector.event_from(dict(ENTRY, COREDUMP_PID="43"), "alpha", "")
        self.assertNotEqual(first["event_id"], other["event_id"])
        self.assertEqual(
            collector.frame_signature("#0 0xabcd func (lib.so + 0x123)"),
            "func (lib.so)",
        )
        self.assertEqual(
            collector.frame_signature("#0 0x9876 func (lib.so + 0x999)"),
            "func (lib.so)",
        )
        self.assertNotIn(
            "SECRET",
            collector.frame_signature("Environment: SECRET=hidden\n#0 0x123 func"),
        )

    def test_failed_delivery_keeps_event_and_success_records_receipt(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            outbox = state / "coredumps-outbox"
            outbox.mkdir()
            (state / "coredumps-seen").mkdir()
            event = collector.event_from(ENTRY, "alpha", "")
            path = outbox / (event["event_id"] + ".json")
            collector.atomic_json(path, event)
            with patch("collector.subprocess.run") as run:
                run.return_value.returncode = 255
                with self.assertRaisesRegex(RuntimeError, "retained"):
                    collector.deliver(outbox, "root@host", "/identity")
                self.assertTrue(path.exists())
                run.return_value.returncode = 0
                run.return_value.stdout = json.dumps({"event_id": "wrong"})
                with self.assertRaisesRegex(RuntimeError, "ACK mismatch"):
                    collector.deliver(outbox, "root@host", "/identity")
                self.assertTrue(path.exists())
                run.return_value.stdout = json.dumps({"event_id": event["event_id"]})
                collector.deliver(outbox, "root@host", "/identity")
                self.assertFalse(path.exists())
                self.assertTrue((state / "coredumps-seen" / path.name).exists())
                self.assertEqual(
                    run.call_args.args[0][-1],
                    "/run/current-system/sw/bin/hermes-crash-ingest --batch",
                )

    def test_batch_delivery_uses_one_ssh_call_and_one_seen_sync(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            outbox, seen = state / "coredumps-outbox", state / "coredumps-seen"
            outbox.mkdir()
            seen.mkdir()
            for pid in ("101", "102", "103"):
                ev = collector.event_from(dict(ENTRY, COREDUMP_PID=pid), "alpha", "")
                collector.atomic_json(outbox / (ev["event_id"] + ".json"), ev)

            def fake_ssh(_cmd, *, input, **_kwargs):
                acks = [
                    json.dumps({"event_id": json.loads(line)["event_id"]})
                    for line in input.splitlines()
                ]
                return type(
                    "Result", (), {"returncode": 0, "stdout": "\n".join(acks) + "\n"}
                )()

            with (
                patch("collector.subprocess.run", side_effect=fake_ssh) as run,
                patch("collector._fsync_dir", wraps=collector._fsync_dir) as fsync_dir,
            ):
                collector.deliver(outbox, "root@host", "/identity")

            self.assertEqual(run.call_count, 1)
            self.assertEqual(list(outbox.glob("*.json")), [])
            self.assertEqual(len(list(seen.glob("*.json"))), 3)
            self.assertEqual(
                [c.args[0] for c in fsync_dir.call_args_list].count(seen), 1
            )

    def test_partial_ack_retains_unacknowledged_events(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            outbox, seen = state / "coredumps-outbox", state / "coredumps-seen"
            outbox.mkdir()
            seen.mkdir()
            first = collector.event_from(dict(ENTRY, COREDUMP_PID="201"), "alpha", "")
            second = collector.event_from(dict(ENTRY, COREDUMP_PID="202"), "alpha", "")
            first_path = outbox / (first["event_id"] + ".json")
            second_path = outbox / (second["event_id"] + ".json")
            collector.atomic_json(first_path, first)
            collector.atomic_json(second_path, second)

            with patch("collector.subprocess.run") as run:
                run.return_value.returncode = 1
                run.return_value.stdout = (
                    json.dumps({"event_id": first["event_id"]}) + "\n"
                )
                with self.assertRaisesRegex(RuntimeError, "retained"):
                    collector.deliver(outbox, "root@host", "/identity")

            self.assertFalse(first_path.exists())
            self.assertTrue((seen / first_path.name).exists())
            self.assertTrue(second_path.exists())
            self.assertFalse((seen / second_path.name).exists())

    def test_journal_cursor_committed_after_durable_spool(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            (state / "coredumps-outbox").mkdir()
            (state / "coredumps-seen").mkdir()
            with (
                patch("collector.subprocess.Popen") as popen,
                patch("collector.subprocess.run") as info,
            ):
                popen.return_value.stdout = [json.dumps(ENTRY)]
                popen.return_value.wait.return_value = 0
                popen.return_value.poll.return_value = 0
                info.return_value.stdout = "#0 0x123 func (lib.so + 0x345)"
                collector.collect(state, "alpha", [])
                self.assertEqual(
                    json.loads((state / "coredumps-cursor.json").read_text()),
                    {"cursor": "cursor1"},
                )
                queued = list((state / "coredumps-outbox").glob("*.json"))
                self.assertEqual(len(queued), 1)
                event = json.loads(queued[0].read_text())
                self.assertEqual(event["frame_signature"], "func (lib.so)")
                info.return_value.stdout = ""
                collector.collect(state, "alpha", [])
                self.assertEqual(json.loads(queued[0].read_text()), event)
                self.assertIn("--after-cursor=cursor1", popen.call_args.args[0])

    def test_collect_batches_outbox_sync_and_cursor_commit(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            outbox = state / "coredumps-outbox"
            outbox.mkdir()
            (state / "coredumps-seen").mkdir()
            entries = [
                dict(
                    ENTRY,
                    COREDUMP_PID="1",
                    COREDUMP_EXE="/nix/store/wine/bin/wine64-preloader",
                    __CURSOR="cursor-1",
                ),
                dict(ENTRY, COREDUMP_PID="2", __CURSOR="cursor-2"),
                dict(ENTRY, COREDUMP_PID="3", __CURSOR="cursor-3"),
            ]
            cursor_writes = []
            real_atomic_json = collector.atomic_json

            def spy_atomic_json(path, value, *args, **kwargs):
                if Path(path).name == "coredumps-cursor.json":
                    cursor_writes.append(value)
                return real_atomic_json(path, value, *args, **kwargs)

            with (
                patch("collector.atomic_json", side_effect=spy_atomic_json),
                patch("collector._fsync_dir", wraps=collector._fsync_dir) as fsync_dir,
                patch("collector.subprocess.Popen") as popen,
                patch("collector.subprocess.run") as info,
            ):
                popen.return_value.stdout = [json.dumps(e) for e in entries]
                popen.return_value.wait.return_value = 0
                popen.return_value.poll.return_value = 0
                info.return_value.stdout = "#0 0x123 func (lib.so + 0x345)"
                collector.collect(state, "alpha", ["wine64-preloader"])

            self.assertEqual(cursor_writes, [{"cursor": "cursor-3"}])
            self.assertEqual(info.call_count, 2)
            self.assertEqual(len(list(outbox.glob("*.json"))), 2)
            self.assertEqual(
                [c.args[0] for c in fsync_dir.call_args_list].count(outbox), 1
            )

    def test_mute_advances_cursor_without_queueing(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            (state / "coredumps-outbox").mkdir()
            with patch("collector.subprocess.Popen") as popen:
                popen.return_value.stdout = [json.dumps(ENTRY)]
                popen.return_value.wait.return_value = 0
                popen.return_value.poll.return_value = 0
                collector.collect(state, "alpha", ["wpaperd"])
                self.assertEqual(list((state / "coredumps-outbox").iterdir()), [])
                self.assertTrue((state / "coredumps-cursor.json").exists())


if __name__ == "__main__":
    unittest.main()
