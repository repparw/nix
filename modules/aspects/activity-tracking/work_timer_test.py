import importlib.util
import json
import random
import sys
import tempfile
import unittest
from datetime import datetime
from pathlib import Path
from unittest.mock import DEFAULT, patch
from urllib.error import HTTPError

source = (
    Path(sys.argv.pop(1))
    if len(sys.argv) > 1 and sys.argv[1].endswith(".py")
    else Path(__file__).with_name("work_timer.py")
)
spec = importlib.util.spec_from_file_location("work_timer", source)
timer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(timer)


def at(hour, minute=0):
    return datetime(2026, 12, 23, hour, minute).timestamp()


class WorkTimerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        root = Path(self.temp.name)
        self.paths = patch.multiple(
            timer,
            BASE=root,
            STATE_PATH=root / "state.json",
            LOG_PATH=root / "sessions.jsonl",
            LOCK_PATH=root / "state.lock",
        )
        self.paths.start()

    def tearDown(self):
        self.paths.stop()
        self.temp.cleanup()

    def toggle(self, action, now):
        with (
            patch.object(sys, "argv", ["work-timer", action]),
            patch.object(timer.time, "time", return_value=now),
        ):
            timer.main()
        return timer.load_state(now)

    def test_midnight_keeps_prior_work_and_first_clock_in(self):
        s = timer.default_state(at(20))
        for t in (at(20), at(21), at(23, 30)):
            s, _ = timer.transition(s, "work-toggle", t)
        end = at(23, 30) + 3600
        s, _ = timer.transition(s, "work-toggle", end)
        self.assertEqual(timer.local_day(s["updated_at"]), "2026-12-23")
        self.assertNotIn("day", s)
        self.assertEqual(s["today_work_seconds"], 7200)
        self.assertEqual(s["day_clock_in_at"], at(20))
        self.assertTrue(s["midday_cued"])

    def test_saved_day_allows_rollback_across_five(self):
        self.toggle("work-toggle", at(3, 49))
        self.toggle("break-toggle", at(4, 49))
        state = self.toggle("work-toggle", at(4, 59))
        self.assertEqual(timer.elapsed_today(state, at(4, 59)), 4200)
        saved = json.loads(timer.STATE_PATH.read_text())
        self.assertEqual(saved.get("day"), "2026-12-22")
        timer.save_state(timer.tick(state, at(5, 1)))
        self.assertEqual(json.loads(timer.STATE_PATH.read_text())["day"], "2026-12-23")

    def test_work_across_five_with_restart_and_call_deferral(self):
        start, boundary, end = at(4, 30), at(5), at(5, 30)
        self.toggle("work-toggle", start)
        original = timer.LOG_PATH.read_bytes()
        with (
            patch.object(timer, "heartbeat"),
            patch.object(timer.subprocess, "run") as send,
        ):
            send.return_value.returncode = 0
            s = timer.daemon_step(boundary, {"status": "in-call"})
            self.assertEqual(timer.logged_today(s, boundary), 0)
            self.assertEqual(s["today_active_seconds"], 0)
            s = timer.daemon_step(end, {"status": "in-call"})
            self.assertEqual(timer.logged_today(s, end), 1800)
            self.assertEqual(s["stretch_seconds"], 3600)
            self.assertEqual(s["today_active_seconds"], 1800)
            self.assertEqual(s["started_at"], start)
            self.assertEqual(timer.LOG_PATH.read_bytes(), original)
            send.assert_not_called()
            timer.daemon_step(end, {"status": "present"})
            timer.daemon_step(end, {"status": "present"})
            send.assert_called_once()

        s = self.toggle("work-toggle", end)
        self.assertEqual(timer.logged_today(s, end), 1800)
        self.assert_session_split("work", start, end)

    def assert_session_split(self, kind, start, end):
        entries = [json.loads(line) for line in timer.LOG_PATH.read_text().splitlines()]
        closed = [entry for entry in entries if entry["kind"] == kind]
        self.assertEqual(closed, [{"at": end, "kind": kind, "duration_seconds": 3600}])
        for point in (start, end):
            day_start = timer.work_day_start(point)
            self.assertEqual(timer.seconds_in_work_day(start, end, day_start), 1800)

    def test_first_tick_after_restart_can_be_clock_out(self):
        s = timer.default_state(at(3))
        for t in (at(3), at(4), at(4, 30)):
            s, _ = timer.transition(s, "work-toggle", t)
        timer.save_state(s)
        end = at(5, 30)
        s = timer.load_state(end)
        self.assertEqual(timer.logged_today(s, end), 1800)
        self.assertIn(
            "elapsed 0h 30m, active 0h 30m", timer.display_status(s, end)["tooltip"]
        )
        s, _ = timer.transition(s, "work-toggle", end)
        self.assertEqual(s["today_work_seconds"], 1800)
        for t in (at(6), at(7)):
            s, _ = timer.transition(s, "work-toggle", t)
        self.assertEqual(s["today_work_seconds"], 5400)

    def test_break_across_five_preserves_elapsed_and_excludes_break(self):
        self.toggle("work-toggle", at(4))
        self.toggle("break-toggle", at(4, 30))
        end = at(5, 30)
        s = timer.load_state(end)
        self.assertIn("B 60m", timer.display_status(s, end)["text"])
        s = self.toggle("break-toggle", end)
        self.assertEqual(timer.logged_today(s, end), 0)
        self.assertEqual(timer.elapsed_today(s, end), 1800)
        self.assertEqual(s["today_active_seconds"], 0)
        self.assert_session_split("break", at(4, 30), end)
        s = self.toggle("work-toggle", at(6))
        self.assertEqual(s["today_work_seconds"], 1800)
        self.assertEqual(timer.elapsed_today(s, at(6)), 3600)
        self.assertEqual(s["today_active_seconds"], 1800)

    def test_split_workday_counts_only_work_but_cue_uses_wall_clock(self):
        s = timer.default_state(at(8))
        for hour in (8, 10, 11):
            s, _ = timer.transition(s, "work-toggle", at(hour))
        timer.tick(s, at(12), "present")
        self.assertEqual(timer.logged_today(s, at(12)), 3 * 3600)
        self.assertTrue(s["midday_visible"])
        for hour in (13, 16, 19):
            s, _ = timer.transition(s, "work-toggle", at(hour))
        self.assertEqual(s["today_work_seconds"], 7 * 3600)
        self.assertEqual(timer.elapsed_today(s, at(19)), 7 * 3600)
        self.assertEqual(s["today_active_seconds"], 7 * 3600)
        self.assertEqual(s["day_clock_in_at"], at(8))
        self.assertTrue(s["midday_cued"])
        self.assertFalse(s["midday_visible"])

    def test_elapsed_includes_breaks_and_away_but_active_includes_only_work_and_calls(
        self,
    ):
        s, _ = timer.transition(timer.default_state(at(8)), "work-toggle", at(8))
        timer.tick(s, at(8, 30), "present")
        timer.tick(s, at(9), "away")
        timer.tick(s, at(9, 15), "in-call")
        s, _ = timer.transition(s, "break-toggle", at(9, 15))
        timer.save_state(s)
        s = timer.load_state(at(9, 30))
        self.assertIn(
            "elapsed 1h 30m, active 0h 45m",
            timer.display_status(s, at(9, 30))["tooltip"],
        )
        s, _ = timer.transition(s, "work-toggle", at(9, 30))
        s, _ = timer.transition(s, "work-toggle", at(11))
        s, _ = timer.transition(s, "work-toggle", at(12))
        self.assertEqual(
            timer.daily_summary(s, at(12)), "elapsed 2h 30m, active 1h 45m"
        )
        self.assertTrue(s["midday_cued"])
        timer.tick(s, at(5) + 86400)
        self.assertEqual(
            timer.daily_summary(s, at(5) + 86400), "elapsed 0h 0m, active 0h 0m"
        )

    def test_timer_lifecycle_away_pause_and_logging(self):
        events = []
        s, ev = timer.transition(timer.default_state(100_000), "work-toggle", 100_000)
        events.extend(ev)
        timer.tick(s, 100_100, "away")
        self.assertEqual(
            (s["stretch_seconds"], timer.logged_today(s, 100_100)), (0, 100)
        )
        timer.tick(s, 100_200, "present")
        self.assertEqual(
            (s["stretch_seconds"], timer.logged_today(s, 100_200)), (100, 200)
        )

        s["break_notified"] = True
        s, ev = timer.transition(s, "break-toggle", 100_200)
        events.extend(ev)
        self.assertEqual(
            (s["state"], s["break_notified"], s["today_work_seconds"]),
            ("break", False, 200),
        )
        s, ev = timer.transition(s, "break-toggle", 100_300)
        events.extend(ev)
        s, ev = timer.transition(s, "work-toggle", 100_450)
        events.extend(ev)
        self.assertEqual((s["state"], s["today_work_seconds"]), ("off", 350))
        self.assertFalse(timer.LOG_PATH.exists())
        self.assertEqual(
            [(e["kind"], e.get("duration_seconds")) for e in events],
            [
                ("work-start", None),
                ("work", 200),
                ("break-start", None),
                ("break", 100),
                ("work-start", None),
                ("work", 150),
            ],
        )

    def test_toggle_starts_when_the_lock_is_acquired(self):
        with (
            patch.object(sys, "argv", ["work-timer", "work-toggle"]),
            patch.object(timer.fcntl, "flock") as lock,
            patch.object(
                timer.time, "time", lambda: at(8, 1) if lock.called else at(8)
            ),
        ):
            timer.main()
        self.assertEqual(timer.load_state()["started_at"], at(8, 1))
        entries = [json.loads(line) for line in timer.LOG_PATH.read_text().splitlines()]
        self.assertEqual(entries, [{"at": at(8, 1), "kind": "work-start"}])

    def test_delayed_probe_cannot_count_time_before_clock_in(self):
        s, _ = timer.transition(timer.default_state(at(5)), "work-toggle", at(5))
        timer.tick(s, at(4, 59), "present")
        timer.tick(s, at(5, 1), "present")
        self.assertEqual(
            timer.daily_summary(s, at(5, 1)), "elapsed 0h 1m, active 0h 1m"
        )
        self.assertEqual(s["stretch_seconds"], 60)

    def test_stale_display_resets_active_across_day_boundary_and_drops_legacy_day(self):
        s, _ = timer.transition(timer.default_state(at(5)), "work-toggle", at(5))
        timer.tick(s, at(5, 30), "present")
        legacy = dict(s, day="2026-12-23")
        timer.save_state(legacy)
        loaded = timer.load_state(at(5, 30))
        self.assertNotIn("day", loaded)
        stale = at(4, 59)
        self.assertEqual(timer.active_today(loaded, stale), 0)
        self.assertEqual(
            timer.daily_summary(loaded, stale), "elapsed 0h 0m, active 0h 0m"
        )
        self.assertIn(
            "elapsed 0h 0m, active 0h 0m",
            timer.display_status(loaded, stale, "present")["tooltip"],
        )

    def test_seeded_timing_invariants(self):
        presences = ("present", "in-call", "away", None)
        actions = ("tick", "stale-tick", "work-toggle", "break-toggle")
        for seed in range(64):
            rng = random.Random(seed)
            now = int(at(5)) - rng.randint(0, 7200)
            s = timer.default_state(now)
            for _ in range(40):
                op = rng.choice(actions)
                if op == "stale-tick":
                    before = dict(s)
                    stale = now - rng.randint(1, 86_400)
                    timer.tick(s, stale, rng.choice(presences))
                    self.assertEqual(s, before)
                    continue
                step = rng.randint(0, 14_400)
                now += step
                if op == "tick":
                    presence = rng.choice(presences)
                    same_day = timer.local_day(s["updated_at"]) == timer.local_day(now)
                    stretch_before = s["stretch_seconds"]
                    active_before = s["today_active_seconds"]
                    timer.tick(s, now, presence)
                    if presence == "away" and same_day:
                        self.assertEqual(s["stretch_seconds"], stretch_before)
                        self.assertEqual(s["today_active_seconds"], active_before)
                else:
                    before = dict(s)
                    updated, _ = timer.transition(s, op, now)
                    self.assertEqual(s, before)
                    s = updated
                active = timer.active_today(s, now)
                logged = timer.logged_today(s, now)
                elapsed = timer.elapsed_today(s, now)
                self.assertGreaterEqual(active, 0)
                self.assertLessEqual(active, logged)
                self.assertLessEqual(logged, elapsed)
            self.assertFalse(timer.LOG_PATH.exists())

    def test_break_nudge_call_deferral_and_one_shot_notify(self):
        s = timer.default_state(100_000)
        s.update(
            state="working", started_at=97_300, stretch_seconds=timer.BREAK_SECONDS - 1
        )
        with patch.object(timer.subprocess, "run") as send:
            send.return_value.returncode = 0
            timer.maybe_notify_break(s, "present")
            s["stretch_seconds"] += 1
            self.assertEqual(
                timer.display_status(s, 100_000, "present")["alt"], "break-due"
            )
            self.assertEqual(
                timer.display_status(s, 100_000, "in-call")["alt"], "working"
            )
            for presence in ("in-call", "away", None):
                timer.maybe_notify_break(s, presence)
            send.assert_not_called()
            timer.maybe_notify_break(s, "present")
            timer.save_state(s)
            timer.maybe_notify_break(timer.load_state(100_000), "present")
            send.assert_called_once()
            self.assertEqual(send.call_args.args[0][0], "notify-send")

    def test_four_hour_midday_cue_is_one_time_per_day(self):
        t0 = at(10)
        s, _ = timer.transition(timer.default_state(t0), "work-toggle", t0)
        timer.tick(s, t0 + timer.SHIFT_SECONDS)
        self.assertEqual(
            timer.display_status(s, t0 + timer.SHIFT_SECONDS, "present")["alt"],
            "midday-due",
        )
        s, _ = timer.transition(s, "work-toggle", t0 + timer.SHIFT_SECONDS + 1)
        s, _ = timer.transition(s, "work-toggle", t0 + timer.SHIFT_SECONDS + 20)
        self.assertTrue(s["midday_cued"])
        self.assertFalse(s["midday_visible"])

    def test_missing_presence_bucket_keeps_first_heartbeat(self):
        bucket = f"/api/0/buckets/aw-watcher-presence_{timer.socket.gethostname()}"
        pulse = f"{bucket}/heartbeat?pulsetime=25"
        missing = HTTPError(pulse, 404, "Not Found", {}, None)
        with patch(
            "urllib.request.urlopen", side_effect=[missing, DEFAULT, DEFAULT]
        ) as send:
            self.assertTrue(timer.heartbeat({"status": "present"}))
        requests = [call.args[0] for call in send.call_args_list]
        self.assertEqual(
            [(r.get_method(), r.selector) for r in requests],
            [("POST", pulse), ("POST", bucket), ("POST", pulse)],
        )
        self.assertEqual(requests[0].data, requests[2].data)

    def test_presence_signals_and_precedence(self):
        for sig, expected in [
            ({"locked": True, "mic_active": True, "afk": False}, "away"),
            ({"locked": False, "mic_active": True, "afk": True}, "in-call"),
            ({"locked": False, "mic_active": False, "afk": True}, "away"),
            ({"locked": False, "mic_active": False, "afk": False}, "present"),
        ]:
            self.assertEqual(timer.derive_presence(sig)["status"], expected)

        sources = json.dumps(
            [{"index": 1, "name": "alsa.monitor"}, {"index": 2, "name": "alsa.mic"}]
        )
        ignored = json.dumps(
            [
                {"source": 1, "corked": False, "properties": {"media.name": "capture"}},
                {
                    "source": 2,
                    "corked": False,
                    "properties": {"media.name": "Peak detect"},
                },
                {"source": 2, "corked": True, "properties": {"media.name": "Discord"}},
            ]
        )
        active = json.dumps(
            [{"source": 2, "corked": False, "properties": {"media.name": "Discord"}}]
        )
        self.assertFalse(timer.mic_active(sources, ignored))
        self.assertTrue(timer.mic_active(sources, active))

        self.assertFalse(
            timer.all_outputs_off(
                json.dumps(
                    {
                        "A": {"current_mode": 0, "logical": {}},
                        "B": {"current_mode": None, "logical": None},
                    }
                )
            )
        )
        self.assertTrue(
            timer.all_outputs_off(
                json.dumps({"A": {"current_mode": None, "logical": None}})
            )
        )
        self.assertFalse(timer.all_outputs_off("{}"))

    def test_idle_mic_skips_source_lookup(self):
        with patch.object(timer, "run", return_value="[]") as run:
            self.assertFalse(timer.mic_active())
            run.assert_called_once_with(
                ["pactl", "-f", "json", "list", "source-outputs"]
            )


if __name__ == "__main__":
    unittest.main()
