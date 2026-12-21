import contextlib
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import sys
import threading
import time
import unittest
from unittest.mock import patch

SCRIPT_PATH = (
    Path(sys.argv.pop(1))
    if len(sys.argv) > 1
    and not sys.argv[1].startswith("-")
    and Path(sys.argv[1]).is_file()
    else Path(__file__).with_name("xm4-mic-ambient.py")
)

spec = importlib.util.spec_from_file_location("xm4_mic_ambient", SCRIPT_PATH)
assert spec is not None and spec.loader is not None
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


def reset_module_state() -> None:
    with mod.state_lock:
        if mod.activate_timer is not None:
            mod.activate_timer.cancel()
            mod.activate_timer = None
        if mod.restore_timer is not None:
            mod.restore_timer.cancel()
            mod.restore_timer = None
        mod.in_ambient = False
        mod.latest_mic_active = False
        mod.activating = False
        mod.restoring = False
        mod.sources_cache = None
        mod.sources_generation = 0
    mod.MIC_SOURCE = ""
    mod.ACTIVATE_DELAY_SECS = 2.0
    mod.RESTORE_DELAY_SECS = 3.0
    mod.IGNORE_APPS = []


class FakeSubscribeProc:
    def __init__(self, lines: list[str], returncode: int = 0) -> None:
        self.stdout = io.StringIO("".join(lines))
        self._returncode = returncode

    def wait(self) -> int:
        return self._returncode


class TimeoutTests(unittest.TestCase):
    def setUp(self) -> None:
        reset_module_state()

    def tearDown(self) -> None:
        reset_module_state()

    def test_pactl_timeout_returns_false_and_logs_stderr(self) -> None:
        captured_kwargs: dict = {}

        def fake_check_output(cmd, **kwargs):
            captured_kwargs.update(kwargs)
            raise subprocess.TimeoutExpired(cmd, kwargs["timeout"])

        stderr = io.StringIO()
        with (
            patch.object(mod.subprocess, "check_output", side_effect=fake_check_output),
            contextlib.redirect_stderr(stderr),
        ):
            self.assertFalse(mod.is_mic_active())

        self.assertEqual(captured_kwargs["timeout"], mod.PACTL_TIMEOUT_SECS)
        self.assertIn("pactl query failed:", stderr.getvalue())

    def test_sonyctl_timeout_returns_false_and_logs_stderr(self) -> None:
        captured_kwargs: dict = {}

        def fake_run(cmd, **kwargs):
            captured_kwargs.update(kwargs)
            raise subprocess.TimeoutExpired(cmd, kwargs["timeout"])

        stderr = io.StringIO()
        with (
            patch.object(mod.subprocess, "run", side_effect=fake_run),
            contextlib.redirect_stderr(stderr),
        ):
            self.assertFalse(mod.run_sonyctl(mod.CMD_AMBIENT))

        self.assertEqual(captured_kwargs["timeout"], mod.SONYCTL_TIMEOUT_SECS)
        self.assertIn("timed out", stderr.getvalue())


class LockDecouplingTests(unittest.TestCase):
    def setUp(self) -> None:
        reset_module_state()

    def tearDown(self) -> None:
        reset_module_state()

    def test_sync_state_does_not_block_during_slow_enter_ambient(self) -> None:
        sonyctl_started = threading.Event()
        release_sonyctl = threading.Event()
        mic_active = True

        def fake_check_output(cmd, **kwargs):
            if "sources" in cmd:
                return json.dumps([{"index": 1, "name": "alsa_input.usb-Mic"}])
            if mic_active:
                return json.dumps(
                    [
                        {
                            "source": 1,
                            "corked": False,
                            "properties": {"application.name": "meet"},
                        }
                    ]
                )
            return json.dumps([])

        def slow_run(cmd, **kwargs):
            sonyctl_started.set()
            release_sonyctl.wait(timeout=2.0)
            return subprocess.CompletedProcess(cmd, 0, "", "")

        stdout = io.StringIO()
        with (
            patch.object(mod.subprocess, "check_output", side_effect=fake_check_output),
            patch.object(mod.subprocess, "run", side_effect=slow_run),
            contextlib.redirect_stdout(stdout),
        ):
            worker = threading.Thread(target=mod.enter_ambient)
            worker.start()
            self.assertTrue(sonyctl_started.wait(timeout=1.0))

            # Mic stops while sonyctl ambient is still in flight.
            mic_active = False
            t0 = time.perf_counter()
            mod.sync_state()
            elapsed = time.perf_counter() - t0

            self.assertLess(elapsed, 0.2)
            release_sonyctl.set()
            worker.join(timeout=2.0)

            with mod.state_lock:
                self.assertTrue(mod.in_ambient)
                self.assertIsNotNone(mod.restore_timer)
                mod.restore_timer.cancel()
                mod.restore_timer = None

        self.assertIn("mic active -> Ambient", stdout.getvalue())

    def test_sync_state_immediate_activate_does_not_hold_state_lock(self) -> None:
        mod.ACTIVATE_DELAY_SECS = 0.0
        sonyctl_started = threading.Event()
        release_sonyctl = threading.Event()

        def fake_check_output(cmd, **kwargs):
            if "sources" in cmd:
                return json.dumps([{"index": 1, "name": "alsa_input.usb-Mic"}])
            return json.dumps(
                [
                    {
                        "source": 1,
                        "corked": False,
                        "properties": {"application.name": "meet"},
                    }
                ]
            )

        def slow_run(cmd, **kwargs):
            sonyctl_started.set()
            release_sonyctl.wait(timeout=2.0)
            return subprocess.CompletedProcess(cmd, 0, "", "")

        with (
            patch.object(mod.subprocess, "check_output", side_effect=fake_check_output),
            patch.object(mod.subprocess, "run", side_effect=slow_run),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            first = threading.Thread(target=mod.sync_state)
            first.start()
            self.assertTrue(sonyctl_started.wait(timeout=1.0))

            t0 = time.perf_counter()
            mod.sync_state()
            elapsed = time.perf_counter() - t0
            self.assertLess(elapsed, 0.2)

            release_sonyctl.set()
            first.join(timeout=2.0)
            self.assertTrue(mod.in_ambient)

    def test_mid_flight_mic_start_during_restore_schedules_activate(self) -> None:
        mod.in_ambient = True
        mod.latest_mic_active = False
        sonyctl_started = threading.Event()
        release_sonyctl = threading.Event()
        mic_active = False

        def fake_check_output(cmd, **kwargs):
            if "sources" in cmd:
                return json.dumps([{"index": 1, "name": "alsa_input.usb-Mic"}])
            if mic_active:
                return json.dumps(
                    [
                        {
                            "source": 1,
                            "corked": False,
                            "properties": {"application.name": "meet"},
                        }
                    ]
                )
            return json.dumps([])

        def slow_run(cmd, **kwargs):
            sonyctl_started.set()
            release_sonyctl.wait(timeout=2.0)
            return subprocess.CompletedProcess(cmd, 0, "", "")

        stdout = io.StringIO()
        with (
            patch.object(mod.subprocess, "check_output", side_effect=fake_check_output),
            patch.object(mod.subprocess, "run", side_effect=slow_run),
            contextlib.redirect_stdout(stdout),
        ):
            worker = threading.Thread(target=mod.restore_anc)
            worker.start()
            self.assertTrue(sonyctl_started.wait(timeout=1.0))

            # Mic restarts while sonyctl anc on is in flight.
            mic_active = True
            t0 = time.perf_counter()
            mod.sync_state()
            elapsed = time.perf_counter() - t0
            self.assertLess(elapsed, 0.2)

            release_sonyctl.set()
            worker.join(timeout=2.0)

            with mod.state_lock:
                self.assertFalse(mod.in_ambient)
                self.assertIsNotNone(mod.activate_timer)
                mod.activate_timer.cancel()
                mod.activate_timer = None

        self.assertIn("mic idle -> ANC on", stdout.getvalue())


class SourceCacheAndCoalescingTests(unittest.TestCase):
    def setUp(self) -> None:
        reset_module_state()

    def tearDown(self) -> None:
        reset_module_state()

    def test_sources_cached_and_refreshed_on_cache_miss(self) -> None:
        source_calls = 0
        outputs_payload = [
            {"source": 1, "corked": False, "properties": {"application.name": "meet"}}
        ]
        sources_payload = [{"index": 1, "name": "alsa_input.usb-Mic"}]

        def fake_check_output(cmd, **kwargs):
            nonlocal source_calls
            if "sources" in cmd:
                source_calls += 1
                return json.dumps(sources_payload)
            return json.dumps(outputs_payload)

        with patch.object(
            mod.subprocess, "check_output", side_effect=fake_check_output
        ):
            self.assertTrue(mod.is_mic_active())
            self.assertTrue(mod.is_mic_active())
            self.assertEqual(source_calls, 1)

            # New source index appears without an "on source " event -> one-time refresh.
            sources_payload = [
                {"index": 1, "name": "alsa_input.usb-Mic"},
                {"index": 2, "name": "alsa_input.usb-Mic2"},
            ]
            outputs_payload = [
                {
                    "source": 2,
                    "corked": False,
                    "properties": {"application.name": "meet"},
                }
            ]
            self.assertTrue(mod.is_mic_active())
            self.assertEqual(source_calls, 2)
            # Subsequent calls hit the refreshed cache.
            self.assertTrue(mod.is_mic_active())
            self.assertEqual(source_calls, 2)

    def test_on_source_subscribe_line_refreshes_cache(self) -> None:
        source_calls = 0
        sources_payload = [{"index": 1, "name": "bluez_input.xm4"}]

        def fake_check_output(cmd, **kwargs):
            nonlocal source_calls
            if "sources" in cmd:
                source_calls += 1
                return json.dumps(sources_payload)
            return json.dumps([])

        lines = [
            "Event 'change' on source #1\n",
            "Event 'change' on source-output #9\n",
        ]
        with (
            patch.object(mod.subprocess, "check_output", side_effect=fake_check_output),
            patch.object(
                mod.subprocess, "Popen", return_value=FakeSubscribeProc(lines)
            ),
        ):
            self.assertEqual(mod.main(), 0)

        # 1 call during startup sync_state(), 1 refresh after "on source " invalidation.
        self.assertEqual(source_calls, 2)

    def test_fifty_source_output_burst_coalesces_pactl_spawns(self) -> None:
        pactl_calls: list[list[str]] = []

        def fake_check_output(cmd, **kwargs):
            pactl_calls.append(cmd)
            if "sources" in cmd:
                return json.dumps([{"index": 1, "name": "alsa_input.usb-Mic"}])
            # Simulate modest pactl latency so the reader loop drains the burst.
            time.sleep(0.01)
            return json.dumps([])

        lines = [f"Event 'change' on source-output #{i}\n" for i in range(50)]
        with (
            patch.object(mod.subprocess, "check_output", side_effect=fake_check_output),
            patch.object(
                mod.subprocess, "Popen", return_value=FakeSubscribeProc(lines)
            ),
        ):
            self.assertEqual(mod.main(), 0)

        source_queries = [c for c in pactl_calls if "sources" in c]
        output_queries = [c for c in pactl_calls if "source-outputs" in c]
        # Startup sync queries sources once; burst reuses cached sources.
        self.assertEqual(len(source_queries), 1)
        # Startup sync (1) + coalesced burst (1..2) << 51.
        self.assertLessEqual(len(output_queries), 3)
        self.assertLessEqual(len(pactl_calls), 4)


if __name__ == "__main__":
    unittest.main()
