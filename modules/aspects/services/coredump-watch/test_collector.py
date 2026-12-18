import json
from pathlib import Path
import subprocess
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

    def test_batch_delivery_uses_one_ssh_call_and_one_seen_dir_sync(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            outbox = state / "coredumps-outbox"
            seen = state / "coredumps-seen"
            outbox.mkdir()
            seen.mkdir()
            events = []
            for pid in ("101", "102", "103", "104"):
                ev = collector.event_from(dict(ENTRY, COREDUMP_PID=pid), "alpha", "")
                collector.atomic_json(outbox / (ev["event_id"] + ".json"), ev)
                events.append(ev)

            def fake_ssh(cmd, *, input, **_kwargs):
                lines = [json.loads(line) for line in input.splitlines() if line]
                stdout = "\n".join(
                    json.dumps({"event_id": ev["event_id"]}) for ev in lines
                )
                return type(
                    "Result",
                    (),
                    {"returncode": 0, "stdout": stdout + "\n", "stderr": ""},
                )()

            with (
                patch("collector.subprocess.run", side_effect=fake_ssh) as run,
                patch("collector._fsync_dir", wraps=collector._fsync_dir) as fsync_dir,
            ):
                collector.deliver(outbox, "root@host", "/identity")

            self.assertEqual(run.call_count, 1)
            self.assertEqual(
                run.call_args.args[0][-1],
                "/run/current-system/sw/bin/hermes-crash-ingest --batch",
            )
            self.assertEqual(list(outbox.glob("*.json")), [])
            self.assertEqual(len(list(seen.glob("*.json"))), len(events))
            seen_syncs = [
                call.args[0]
                for call in fsync_dir.call_args_list
                if call.args[0] == seen
            ]
            self.assertEqual(len(seen_syncs), 1)

    def test_partial_ack_retains_unacknowledged_outbox_files(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            outbox = state / "coredumps-outbox"
            seen = state / "coredumps-seen"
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
                run.return_value.stderr = '{"error": "ValueError"}\n'
                with self.assertRaisesRegex(RuntimeError, "retained"):
                    collector.deliver(outbox, "root@host", "/identity")

            self.assertFalse(first_path.exists())
            self.assertTrue((seen / first_path.name).exists())
            self.assertTrue(second_path.exists())
            self.assertFalse((seen / second_path.name).exists())

    def test_unrecognized_batch_flag_falls_back_to_single_event_delivery(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            outbox = state / "coredumps-outbox"
            seen = state / "coredumps-seen"
            outbox.mkdir()
            seen.mkdir()
            first = collector.event_from(dict(ENTRY, COREDUMP_PID="301"), "alpha", "")
            second = collector.event_from(dict(ENTRY, COREDUMP_PID="302"), "alpha", "")
            for ev in (first, second):
                collector.atomic_json(outbox / (ev["event_id"] + ".json"), ev)

            calls = []

            def fake_ssh(cmd, *, input, **_kwargs):
                calls.append(cmd[-1])
                if cmd[-1].endswith("--batch"):
                    return type(
                        "Result",
                        (),
                        {
                            "returncode": 2,
                            "stdout": "",
                            "stderr": "triage.py: error: unrecognized arguments: --batch\n",
                        },
                    )()
                ev = json.loads(input)
                return type(
                    "Result",
                    (),
                    {
                        "returncode": 0,
                        "stdout": json.dumps({"event_id": ev["event_id"]}) + "\n",
                        "stderr": "",
                    },
                )()

            with patch("collector.subprocess.run", side_effect=fake_ssh):
                collector.deliver(outbox, "root@host", "/identity")

            self.assertEqual(
                calls,
                [
                    "/run/current-system/sw/bin/hermes-crash-ingest --batch",
                    "/run/current-system/sw/bin/hermes-crash-ingest",
                    "/run/current-system/sw/bin/hermes-crash-ingest",
                ],
            )
            self.assertEqual(list(outbox.glob("*.json")), [])
            self.assertEqual(len(list(seen.glob("*.json"))), 2)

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

    def test_collect_writes_cursor_once_per_batch_and_skips_muted_subprocesses(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            (state / "coredumps-outbox").mkdir()
            (state / "coredumps-seen").mkdir()
            entries = [
                dict(
                    ENTRY,
                    COREDUMP_PID="1",
                    COREDUMP_EXE="/nix/store/wine/bin/wine64-preloader",
                    __CURSOR="cursor-1",
                ),
                dict(ENTRY, COREDUMP_PID="2", __CURSOR="cursor-2"),
                dict(
                    ENTRY,
                    COREDUMP_PID="3",
                    COREDUMP_EXE="/nix/store/wine/bin/wine64-preloader",
                    __CURSOR="cursor-3",
                ),
                dict(ENTRY, COREDUMP_PID="4", __CURSOR="cursor-4"),
                dict(ENTRY, COREDUMP_PID="5", __CURSOR="cursor-5"),
            ]
            cursor_writes = []
            real_atomic_json = collector.atomic_json

            def spy_atomic_json(path, value, *args, **kwargs):
                if Path(path).name == "coredumps-cursor.json":
                    cursor_writes.append(value)
                return real_atomic_json(path, value, *args, **kwargs)

            with (
                patch("collector.atomic_json", side_effect=spy_atomic_json),
                patch("collector.subprocess.Popen") as popen,
                patch("collector.subprocess.run") as info,
            ):
                popen.return_value.stdout = [json.dumps(e) for e in entries]
                popen.return_value.wait.return_value = 0
                popen.return_value.poll.return_value = 0
                info.return_value.stdout = "#0 0x123 func (lib.so + 0x345)"
                collector.collect(state, "alpha", ["wine64-preloader"])

            self.assertEqual(len(cursor_writes), 1)
            self.assertEqual(cursor_writes[0], {"cursor": "cursor-5"})
            self.assertEqual(info.call_count, 3)
            self.assertEqual(len(list((state / "coredumps-outbox").glob("*.json"))), 3)

    def test_mute_advances_cursor_without_queueing(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            (state / "coredumps-outbox").mkdir()
            with (
                patch("collector.subprocess.Popen") as popen,
                patch("collector.subprocess.run") as info,
            ):
                popen.return_value.stdout = [json.dumps(ENTRY)]
                popen.return_value.wait.return_value = 0
                popen.return_value.poll.return_value = 0
                collector.collect(state, "alpha", ["wpaperd"])
                self.assertEqual(list((state / "coredumps-outbox").iterdir()), [])
                self.assertTrue((state / "coredumps-cursor.json").exists())
                info.assert_not_called()

    def test_bounded_burst_partial_delivery_failure_and_restart(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            outbox = state / "coredumps-outbox"
            seen = state / "coredumps-seen"
            outbox.mkdir()
            seen.mkdir()
            entries = []
            for i in range(1, 21):
                exe = (
                    "/nix/store/wine/bin/wine64-preloader"
                    if i % 5 == 0
                    else ENTRY["COREDUMP_EXE"]
                )
                entries.append(
                    dict(
                        ENTRY,
                        COREDUMP_PID=str(1000 + i),
                        COREDUMP_EXE=exe,
                        __CURSOR=f"cursor-{i}",
                    )
                )

            with (
                patch("collector.subprocess.Popen") as popen,
                patch("collector.subprocess.run") as info,
                patch("collector._fsync_dir", wraps=collector._fsync_dir) as fsync_dir,
            ):
                popen.return_value.stdout = [json.dumps(e) for e in entries]
                popen.return_value.wait.return_value = 0
                popen.return_value.poll.return_value = 0
                info.return_value.stdout = "#0 0x123 func (lib.so + 0x345)"
                collector.collect(state, "alpha", ["wine64-preloader"])

            self.assertEqual(
                json.loads((state / "coredumps-cursor.json").read_text()),
                {"cursor": "cursor-20"},
            )
            self.assertEqual(len(list(outbox.glob("*.json"))), 16)
            outbox_syncs = [
                call.args[0]
                for call in fsync_dir.call_args_list
                if call.args[0] == outbox
            ]
            self.assertEqual(len(outbox_syncs), 1)

            sent_batches = []

            def partial_then_full_ssh(cmd, *, input, **_kwargs):
                batch = [json.loads(line) for line in input.splitlines() if line]
                sent_batches.append([ev["event_id"] for ev in batch])
                if len(sent_batches) == 1:
                    acked = batch[:10]
                    stdout = (
                        "\n".join(
                            json.dumps({"event_id": ev["event_id"]}) for ev in acked
                        )
                        + "\n"
                    )
                    return type(
                        "Result",
                        (),
                        {
                            "returncode": 1,
                            "stdout": stdout,
                            "stderr": '{"error": "OSError"}\n',
                        },
                    )()
                stdout = (
                    "\n".join(json.dumps({"event_id": ev["event_id"]}) for ev in batch)
                    + "\n"
                )
                return type(
                    "Result", (), {"returncode": 0, "stdout": stdout, "stderr": ""}
                )()

            with (
                patch(
                    "collector.subprocess.run", side_effect=partial_then_full_ssh
                ) as run,
                patch("collector._fsync_dir", wraps=collector._fsync_dir) as fsync_dir,
            ):
                with self.assertRaisesRegex(RuntimeError, "retained"):
                    collector.deliver(outbox, "root@host", "/identity")

                first_acked = set(sent_batches[0][:10])
                first_unacked = set(sent_batches[0][10:])
                self.assertEqual(len(first_acked), 10)
                self.assertEqual(len(first_unacked), 6)
                self.assertEqual({p.stem for p in outbox.glob("*.json")}, first_unacked)
                self.assertEqual({p.stem for p in seen.glob("*.json")}, first_acked)

                # Restart: collect from persisted cursor (no new entries) and retry deliver.
                with patch("collector.subprocess.Popen") as restart_popen:
                    restart_popen.return_value.stdout = []
                    restart_popen.return_value.wait.return_value = 0
                    restart_popen.return_value.poll.return_value = 0
                    collector.collect(state, "alpha", ["wine64-preloader"])
                    self.assertIn(
                        "--after-cursor=cursor-20", restart_popen.call_args.args[0]
                    )

                collector.deliver(outbox, "root@host", "/identity")

            self.assertEqual(run.call_count, 2)
            self.assertEqual(len(sent_batches), 2)
            # Acknowledged events are never sent again; unacknowledged events are retried.
            self.assertEqual(set(sent_batches[1]), first_unacked)
            self.assertTrue(first_acked.isdisjoint(set(sent_batches[1])))
            self.assertEqual(list(outbox.glob("*.json")), [])
            self.assertEqual(
                {p.stem for p in seen.glob("*.json")}, first_acked | first_unacked
            )
            seen_syncs = [
                call.args[0]
                for call in fsync_dir.call_args_list
                if call.args[0] == seen
            ]
            self.assertEqual(len(seen_syncs), 2)

    def test_collect_cursor_never_advances_past_failed_event_across_restart(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            outbox = state / "coredumps-outbox"
            seen = state / "coredumps-seen"
            outbox.mkdir()
            seen.mkdir()
            cursor_file = state / "coredumps-cursor.json"
            collector.atomic_json(cursor_file, {"cursor": "cursor-0"})

            entries = [
                dict(ENTRY, COREDUMP_PID=str(i), __CURSOR=f"cursor-{i}")
                for i in range(1, 7)
            ]

            def fail_info_on_4(cmd, **_kwargs):
                if "COREDUMP_PID=4" in cmd:
                    raise subprocess.TimeoutExpired(cmd, 30)
                return type("Result", (), {"stdout": "#0 0x123 func (lib.so)"})()

            # 1) coredumpctl failure on event 4 must not advance persisted cursor.
            with (
                patch("collector.subprocess.Popen") as popen,
                patch("collector.subprocess.run", side_effect=fail_info_on_4),
            ):
                popen.return_value.stdout = [json.dumps(e) for e in entries]
                popen.return_value.wait.return_value = 0
                popen.return_value.poll.return_value = 0
                with self.assertRaises(subprocess.TimeoutExpired):
                    collector.collect(state, "alpha", [])
            self.assertEqual(
                json.loads(cursor_file.read_text()), {"cursor": "cursor-0"}
            )

            # 2) Mid-batch outbox write failure on event 4 must not advance persisted cursor.
            real_atomic_json = collector.atomic_json
            writes = 0

            def fail_write_on_4(path, value, *args, **kwargs):
                nonlocal writes
                if Path(path).parent == outbox:
                    writes += 1
                    if writes == 4:
                        raise OSError("disk full")
                return real_atomic_json(path, value, *args, **kwargs)

            with (
                patch("collector.subprocess.Popen") as popen,
                patch("collector.subprocess.run") as info,
                patch("collector.atomic_json", side_effect=fail_write_on_4),
            ):
                popen.return_value.stdout = [json.dumps(e) for e in entries]
                popen.return_value.wait.return_value = 0
                popen.return_value.poll.return_value = 0
                info.return_value.stdout = "#0 0x123 func (lib.so)"
                with self.assertRaises(OSError):
                    collector.collect(state, "alpha", [])
            self.assertEqual(len(list(outbox.glob("*.json"))), 3)
            self.assertEqual(
                json.loads(cursor_file.read_text()), {"cursor": "cursor-0"}
            )

            # 3) Outbox directory fsync failure after spooling all 6 must not advance cursor.
            real_fsync_dir = collector._fsync_dir

            def fail_outbox_fsync(path):
                if Path(path) == outbox:
                    raise OSError("io error")
                return real_fsync_dir(path)

            with (
                patch("collector.subprocess.Popen") as popen,
                patch("collector.subprocess.run") as info,
                patch("collector._fsync_dir", side_effect=fail_outbox_fsync),
            ):
                popen.return_value.stdout = [json.dumps(e) for e in entries]
                popen.return_value.wait.return_value = 0
                popen.return_value.poll.return_value = 0
                info.return_value.stdout = "#0 0x123 func (lib.so)"
                with self.assertRaises(OSError):
                    collector.collect(state, "alpha", [])
            self.assertEqual(len(list(outbox.glob("*.json"))), 6)
            self.assertEqual(
                json.loads(cursor_file.read_text()), {"cursor": "cursor-0"}
            )

            # 4) Restart succeeds from cursor-0, still syncs outbox once, and commits cursor-6.
            with (
                patch("collector.subprocess.Popen") as popen,
                patch("collector.subprocess.run") as info,
                patch("collector._fsync_dir", wraps=collector._fsync_dir) as fsync_dir,
            ):
                popen.return_value.stdout = [json.dumps(e) for e in entries]
                popen.return_value.wait.return_value = 0
                popen.return_value.poll.return_value = 0
                info.return_value.stdout = "#0 0x123 func (lib.so)"
                collector.collect(state, "alpha", [])
                self.assertIn("--after-cursor=cursor-0", popen.call_args.args[0])

            self.assertEqual(len(list(outbox.glob("*.json"))), 6)
            self.assertEqual(
                json.loads(cursor_file.read_text()), {"cursor": "cursor-6"}
            )
            outbox_syncs = [
                call.args[0]
                for call in fsync_dir.call_args_list
                if call.args[0] == outbox
            ]
            self.assertEqual(len(outbox_syncs), 1)


if __name__ == "__main__":
    unittest.main()
