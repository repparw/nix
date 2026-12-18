import fcntl
import io
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import threading
import time
from types import ModuleType, SimpleNamespace
import unittest
from unittest.mock import patch

with patch.dict(
    sys.modules, {"jwt": ModuleType("jwt"), "requests": ModuleType("requests")}
):
    import tplink_visitors as visitor

MAC = "02-AB-CD-00-00-01"
MAC_2 = "02-AB-CD-00-00-02"
ENTITY = "device_tracker.lan_device"
ENTITY_2 = "device_tracker.lan_device_2"


def assert_state_lock_not_held(testcase):
    lock_path = visitor.state_lock_path()
    with open(lock_path, "a") as fd:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            testcase.fail("State lock LOCK_EX is held during network call")
        else:
            fcntl.flock(fd, fcntl.LOCK_UN)


def _clear_caches():
    for fn in (visitor.tracker_registry, visitor.person_map, visitor.ha_token):
        if hasattr(fn, "cache_clear"):
            fn.cache_clear()


class VisitorTest(unittest.TestCase):
    def setUp(self):
        _clear_caches()
        self.addCleanup(_clear_caches)

    def test_reply_uses_live_registry_and_keeps_existing_visit_count(self):
        entry = {
            "platform": "lan_presence",
            "unique_id": "02:ab:cd:00:00:01",
            "entity_id": ENTITY,
            "name": None,
            "labels": [],
        }

        def ha_ws(payload):
            if payload["type"] == "config/entity_registry/list":
                return [entry.copy()]
            self.assertEqual(payload["type"], "config/entity_registry/update")
            self.assertEqual(payload["entity_id"], ENTITY)
            entry.update(
                name=payload.get("name", entry["name"]), labels=payload["labels"]
            )

        with TemporaryDirectory() as directory:
            state = Path(directory) / "state.json"
            state.write_text(
                json.dumps(
                    {
                        "devices": {
                            MAC: {
                                "name": "Unknown device",
                                "visits": 3,
                                "pending_since": 1,
                            }
                        }
                    }
                )
            )
            visitor.tracker_registry.cache_clear()
            self.addCleanup(visitor.tracker_registry.cache_clear)
            with (
                patch.object(visitor, "STATE_F", str(state)),
                patch.object(visitor, "ha_ws", side_effect=ha_ws),
                patch.object(visitor, "person_map", return_value={}),
                patch.object(visitor, "set_state"),
                patch.object(visitor, "clear_prompt"),
            ):
                visitor.classify("name", "02ABCD000001", "Guest phone")
                self.assertEqual(entry["name"], "Guest phone")
                self.assertEqual(entry["labels"], [visitor.VISITOR_LABEL])
                devices = json.loads(state.read_text())["devices"]
                self.assertEqual(set(devices), {MAC})
                device = devices[MAC]
                self.assertEqual(device["visits"], 3)
                self.assertEqual(device["entity"], ENTITY)
                self.assertEqual(device["labels"], [visitor.VISITOR_LABEL])
                self.assertEqual(device["last_classified"], "visitor")
                self.assertNotIn("pending_since", device)
                visitor.classify("ignore", "02ABCD000001")
                device = json.loads(state.read_text())["devices"][MAC]
                self.assertEqual(device["visits"], 3)
                self.assertEqual(device["labels"], [visitor.IGNORED_LABEL])
                self.assertEqual(device["last_classified"], "ignored")

    def test_no_network_calls_hold_state_lock(self):
        entry = {
            "platform": "lan_presence",
            "unique_id": "02:ab:cd:00:00:01",
            "entity_id": ENTITY,
            "name": None,
            "labels": [],
        }
        network_calls = []

        def ha_ws(payload):
            assert_state_lock_not_held(self)
            network_calls.append(("ws", payload["type"]))
            if payload["type"] == "config/entity_registry/list":
                return [entry.copy()]
            entry.update(
                name=payload.get("name", entry["name"]), labels=payload["labels"]
            )
            return {}

        def ha_request(method, url, payload=None):
            assert_state_lock_not_held(self)
            network_calls.append(("http", method, url))
            if url in ("/api/template", "/api/states"):
                return SimpleNamespace(status_code=200, text="[]", json=lambda: [])
            return SimpleNamespace(status_code=200, text="{}", json=lambda: {})

        with TemporaryDirectory() as directory:
            state = Path(directory) / "state.json"
            log_file = Path(directory) / "events.log"
            visitor.tracker_registry.cache_clear()
            self.addCleanup(visitor.tracker_registry.cache_clear)
            with (
                patch.object(visitor, "STATE_F", str(state)),
                patch.object(visitor, "LOG_F", str(log_file)),
                patch.object(visitor, "ha_ws", side_effect=ha_ws),
                patch.object(visitor, "ha_request", side_effect=ha_request),
                patch("sys.stdout", new_callable=io.StringIO),
            ):
                visitor.arrival("02:ab:cd:00:00:01", "Phone")
                visitor.classify("name", "02ABCD000001", "Guest phone")
                visitor.classify("ignore", "02ABCD000001")
                visitor.mark_visitor("02ABCD000001")
                visitor.review()
                visitor.test()

        self.assertGreater(len(network_calls), 0)
        self.assertTrue(any(c[0] == "ws" for c in network_calls))
        self.assertTrue(any(c[0] == "http" for c in network_calls))

    def test_delayed_notify_does_not_block_departure_snapshot_or_other_arrival(self):
        notify_entered = threading.Event()
        errors = []

        def slow_notify(title, message, actions=None, tag=None):
            if tag == "tptk_02ABCD000001":
                notify_entered.set()
                time.sleep(1.0)
            return True

        with TemporaryDirectory() as directory:
            state = Path(directory) / "state.json"
            log_file = Path(directory) / "events.log"
            visitor.tracker_registry.cache_clear()
            self.addCleanup(visitor.tracker_registry.cache_clear)
            with (
                patch.object(visitor, "STATE_F", str(state)),
                patch.object(visitor, "LOG_F", str(log_file)),
                patch.object(visitor, "ha_ws", return_value=[]),
                patch.object(visitor, "person_map", return_value={}),
                patch.object(visitor, "notify", side_effect=slow_notify),
                patch.object(visitor, "set_state"),
                patch("sys.stdout", new_callable=io.StringIO),
            ):

                def run_slow_arrival():
                    try:
                        visitor.arrival("02:ab:cd:00:00:01", "Slow phone")
                    except Exception as exc:
                        errors.append(exc)

                t = threading.Thread(target=run_slow_arrival)
                t.start()
                self.assertTrue(
                    notify_entered.wait(timeout=2.0),
                    "Slow arrival did not reach notify()",
                )

                t0 = time.monotonic()
                visitor.departure("02:ab:cd:00:00:01", "")
                visitor.snapshot()
                visitor.arrival("02:ab:cd:00:00:02", "Other phone")
                elapsed = time.monotonic() - t0

                self.assertLess(
                    elapsed,
                    0.5,
                    f"Concurrent commands blocked on delayed notify(): {elapsed:.3f}s",
                )
                t.join(timeout=3.0)
                self.assertFalse(t.is_alive())
                self.assertEqual(errors, [])

                devices = json.loads(state.read_text())["devices"]
                self.assertEqual(devices[MAC]["visits"], 1)
                self.assertIn("last_departure", devices[MAC])
                self.assertEqual(devices[MAC_2]["visits"], 1)

    def test_overlapping_arrivals_same_mac_increment_once_and_notify_once(self):
        barrier = threading.Barrier(2)
        notify_calls = []
        notify_lock = threading.Lock()
        errors = []

        def synced_person_map():
            barrier.wait(timeout=2.0)
            return {}

        def record_notify(title, message, actions=None, tag=None):
            with notify_lock:
                notify_calls.append((title, message, tag))
            return True

        with TemporaryDirectory() as directory:
            state = Path(directory) / "state.json"
            log_file = Path(directory) / "events.log"
            visitor.tracker_registry.cache_clear()
            self.addCleanup(visitor.tracker_registry.cache_clear)
            with (
                patch.object(visitor, "STATE_F", str(state)),
                patch.object(visitor, "LOG_F", str(log_file)),
                patch.object(visitor, "ha_ws", return_value=[]),
                patch.object(visitor, "person_map", side_effect=synced_person_map),
                patch.object(visitor, "notify", side_effect=record_notify),
                patch.object(visitor, "set_state"),
                patch("sys.stdout", new_callable=io.StringIO),
            ):

                def run_arrival():
                    try:
                        visitor.arrival("02:ab:cd:00:00:01", "Phone")
                    except Exception as exc:
                        errors.append(exc)

                t1 = threading.Thread(target=run_arrival)
                t2 = threading.Thread(target=run_arrival)
                t1.start()
                t2.start()
                t1.join(timeout=3.0)
                t2.join(timeout=3.0)
                self.assertEqual(errors, [])

                devices = json.loads(state.read_text())["devices"]
                self.assertEqual(devices[MAC]["visits"], 1)
                self.assertEqual(len(notify_calls), 1)

    def test_classify_during_paused_arrival_preserves_classification_and_visits(self):
        entries = [
            {
                "platform": "lan_presence",
                "unique_id": "02:ab:cd:00:00:01",
                "entity_id": ENTITY,
                "name": None,
                "labels": [],
            },
            {
                "platform": "lan_presence",
                "unique_id": "02:ab:cd:00:00:02",
                "entity_id": ENTITY_2,
                "name": None,
                "labels": [],
            },
        ]
        entries_lock = threading.Lock()
        notify_entered = threading.Event()
        release_notify = threading.Event()
        errors = []

        def ha_ws(payload):
            with entries_lock:
                if payload["type"] == "config/entity_registry/list":
                    return [e.copy() for e in entries]
                for e in entries:
                    if e["entity_id"] == payload["entity_id"]:
                        e.update(
                            name=payload.get("name", e["name"]),
                            labels=payload["labels"],
                        )
            return {}

        def paused_notify(title, message, actions=None, tag=None):
            notify_entered.set()
            self.assertTrue(release_notify.wait(timeout=3.0))
            return True

        with TemporaryDirectory() as directory:
            state = Path(directory) / "state.json"
            log_file = Path(directory) / "events.log"
            state.write_text(
                json.dumps(
                    {
                        "devices": {
                            MAC: {
                                "name": "Unknown device",
                                "visits": 3,
                                "pending_since": 1,
                            }
                        }
                    }
                )
            )
            visitor.tracker_registry.cache_clear()
            self.addCleanup(visitor.tracker_registry.cache_clear)
            with (
                patch.object(visitor, "STATE_F", str(state)),
                patch.object(visitor, "LOG_F", str(log_file)),
                patch.object(visitor, "ha_ws", side_effect=ha_ws),
                patch.object(visitor, "person_map", return_value={}),
                patch.object(visitor, "notify", side_effect=paused_notify),
                patch.object(visitor, "set_state"),
                patch.object(visitor, "clear_prompt"),
                patch("sys.stdout", new_callable=io.StringIO),
            ):

                def run_arrival():
                    try:
                        visitor.arrival("02:ab:cd:00:00:02", "Second phone")
                    except Exception as exc:
                        errors.append(exc)

                t = threading.Thread(target=run_arrival)
                t.start()
                self.assertTrue(
                    notify_entered.wait(timeout=2.0),
                    "Arrival did not pause in notify()",
                )

                visitor.classify("name", "02ABCD000001", "Guest phone")
                release_notify.set()
                t.join(timeout=3.0)
                self.assertEqual(errors, [])

                devices = json.loads(state.read_text())["devices"]
                self.assertEqual(devices[MAC]["assigned_name"], "Guest phone")
                self.assertEqual(devices[MAC]["last_classified"], "visitor")
                self.assertTrue(devices[MAC]["visitor"])
                self.assertEqual(devices[MAC]["visits"], 3)
                self.assertEqual(devices[MAC]["labels"], [visitor.VISITOR_LABEL])
                self.assertNotIn("pending_since", devices[MAC])
                self.assertEqual(devices[MAC_2]["visits"], 1)

    def test_concurrent_log_preserves_all_lines(self):
        with TemporaryDirectory() as directory:
            log_file = Path(directory) / "events.log"
            threads_count = 8
            per_thread = 25
            errors = []

            with patch.object(visitor, "LOG_F", str(log_file)):

                def writer(tid):
                    try:
                        for i in range(per_thread):
                            visitor.log(f"worker={tid} seq={i}")
                    except Exception as exc:
                        errors.append(exc)

                threads = [
                    threading.Thread(target=writer, args=(tid,))
                    for tid in range(threads_count)
                ]
                for t in threads:
                    t.start()
                for t in threads:
                    t.join(timeout=5.0)

            self.assertEqual(errors, [])
            lines = log_file.read_text().splitlines()
            self.assertEqual(len(lines), threads_count * per_thread)
            expected = {
                f"worker={tid} seq={i}"
                for tid in range(threads_count)
                for i in range(per_thread)
            }
            actual = {line.split(" ", 2)[2] for line in lines}
            self.assertEqual(actual, expected)

    def test_overlap_arrival_departure_review_during_stalled_ha_lookup(self):
        entry = {
            "platform": "lan_presence",
            "unique_id": "02:ab:cd:00:00:01",
            "entity_id": ENTITY,
            "name": None,
            "labels": [],
        }
        lookup_entered = threading.Event()
        release_lookup = threading.Event()
        stalled_once = False
        req_lock = threading.Lock()
        notifications = []
        review_values = []
        errors = []

        def fake_ha_request(method, url, payload=None):
            nonlocal stalled_once
            assert_state_lock_not_held(self)
            if url in ("/api/template", "/api/states"):
                should_stall = False
                with req_lock:
                    if not stalled_once:
                        stalled_once = True
                        should_stall = True
                if should_stall:
                    lookup_entered.set()
                    self.assertTrue(
                        release_lookup.wait(timeout=3.0),
                        "Stalled HA lookup was not released",
                    )
                return SimpleNamespace(status_code=200, text="[]", json=lambda: [])
            if url == "/api/services/notify/mobile_app_s23u":
                with req_lock:
                    notifications.append(payload)
                return SimpleNamespace(status_code=200, json=lambda: {})
            if url == "/api/services/input_text/set_value":
                with req_lock:
                    review_values.append(payload["value"])
                return SimpleNamespace(status_code=200, json=lambda: {})
            raise AssertionError(f"Unexpected HA request: {method} {url}")

        with TemporaryDirectory() as directory:
            state = Path(directory) / "state.json"
            log_file = Path(directory) / "events.log"
            prior_dep = int(time.time()) - visitor.NEW_VISIT_GAP - 60
            state.write_text(
                json.dumps(
                    {
                        "devices": {
                            MAC: {
                                "name": "Phone",
                                "entity": ENTITY,
                                "labels": [],
                                "visits": 1,
                                "first_seen": prior_dep - 60,
                                "last_seen": prior_dep - 10,
                                "last_departure": prior_dep,
                                "last_classified": "none",
                            }
                        },
                        "outbox_seq": 0,
                    }
                )
            )
            visitor.tracker_registry.cache_clear()
            self.addCleanup(visitor.tracker_registry.cache_clear)
            with (
                patch.object(visitor, "STATE_F", str(state)),
                patch.object(visitor, "LOG_F", str(log_file)),
                patch.object(visitor, "ha_ws", return_value=[entry]),
                patch.object(visitor, "ha_request", side_effect=fake_ha_request),
                patch("sys.stdout", new_callable=io.StringIO),
            ):

                def run_arrival():
                    try:
                        visitor.arrival("02:ab:cd:00:00:01", "Phone")
                    except Exception as exc:
                        errors.append(exc)

                t = threading.Thread(target=run_arrival)
                t.start()
                self.assertTrue(
                    lookup_entered.wait(timeout=2.0),
                    "Arrival did not reach stalled HA lookup",
                )

                t0 = time.monotonic()
                visitor.departure("02:ab:cd:00:00:01", "")
                visitor.review()
                elapsed = time.monotonic() - t0
                self.assertLess(
                    elapsed,
                    0.5,
                    f"departure/review blocked on stalled HA lookup: {elapsed:.3f}s",
                )

                release_lookup.set()
                t.join(timeout=3.0)
                self.assertFalse(t.is_alive())
                self.assertEqual(errors, [])

                device = json.loads(state.read_text())["devices"][MAC]
                self.assertEqual(device["visits"], 2)
                self.assertIn("last_departure", device)
                self.assertGreater(device["last_departure"], prior_dep)
                self.assertEqual(device["last_classified"], "none")
                self.assertGreater(device.get("pending_since", 0), 0)
                self.assertGreater(device.get("last_visit_notified", 0), 0)

                titles = [n["title"] for n in notifications]
                self.assertEqual(titles.count("Unidentified Wi-Fi device"), 1)
                self.assertEqual(titles.count("Wi-Fi devices needing review"), 1)
                self.assertEqual(review_values[-1], "Phone (visit 2)")

                log_lines = log_file.read_text().splitlines()
                self.assertEqual(sum("visit#2 " in line for line in log_lines), 1)
                self.assertEqual(sum("departure mac=" in line for line in log_lines), 1)
                self.assertEqual(
                    sum("digest sent: 1 pending" in line for line in log_lines), 1
                )

    def test_overlap_arrival_departure_review_during_stalled_notify(self):
        entry = {
            "platform": "lan_presence",
            "unique_id": "02:ab:cd:00:00:01",
            "entity_id": ENTITY,
            "name": None,
            "labels": [],
        }
        notify_entered = threading.Event()
        release_notify = threading.Event()
        req_lock = threading.Lock()
        notifications = []
        review_values = []
        errors = []

        def fake_ha_request(method, url, payload=None):
            assert_state_lock_not_held(self)
            if url in ("/api/template", "/api/states"):
                return SimpleNamespace(status_code=200, text="[]", json=lambda: [])
            if url == "/api/services/notify/mobile_app_s23u":
                if payload.get("title") == "Unidentified Wi-Fi device":
                    notify_entered.set()
                    self.assertTrue(
                        release_notify.wait(timeout=3.0),
                        "Stalled arrival notify was not released",
                    )
                with req_lock:
                    notifications.append(payload)
                return SimpleNamespace(status_code=200, json=lambda: {})
            if url == "/api/services/input_text/set_value":
                with req_lock:
                    review_values.append(payload["value"])
                return SimpleNamespace(status_code=200, json=lambda: {})
            raise AssertionError(f"Unexpected HA request: {method} {url}")

        with TemporaryDirectory() as directory:
            state = Path(directory) / "state.json"
            log_file = Path(directory) / "events.log"
            prior_dep = int(time.time()) - visitor.NEW_VISIT_GAP - 60
            state.write_text(
                json.dumps(
                    {
                        "devices": {
                            MAC: {
                                "name": "Phone",
                                "entity": ENTITY,
                                "labels": [],
                                "visits": 1,
                                "first_seen": prior_dep - 60,
                                "last_seen": prior_dep - 10,
                                "last_departure": prior_dep,
                                "last_classified": "none",
                            }
                        },
                        "outbox_seq": 0,
                    }
                )
            )
            visitor.tracker_registry.cache_clear()
            self.addCleanup(visitor.tracker_registry.cache_clear)
            with (
                patch.object(visitor, "STATE_F", str(state)),
                patch.object(visitor, "LOG_F", str(log_file)),
                patch.object(visitor, "ha_ws", return_value=[entry]),
                patch.object(visitor, "ha_request", side_effect=fake_ha_request),
                patch("sys.stdout", new_callable=io.StringIO),
            ):

                def run_arrival():
                    try:
                        visitor.arrival("02:ab:cd:00:00:01", "Phone")
                    except Exception as exc:
                        errors.append(exc)

                t = threading.Thread(target=run_arrival)
                t.start()
                self.assertTrue(
                    notify_entered.wait(timeout=2.0),
                    "Arrival did not reach stalled notify()",
                )

                t0 = time.monotonic()
                visitor.departure("02:ab:cd:00:00:01", "")
                visitor.review()
                elapsed = time.monotonic() - t0
                self.assertLess(
                    elapsed,
                    0.5,
                    f"departure/review blocked on stalled notify(): {elapsed:.3f}s",
                )

                release_notify.set()
                t.join(timeout=3.0)
                self.assertFalse(t.is_alive())
                self.assertEqual(errors, [])

                device = json.loads(state.read_text())["devices"][MAC]
                self.assertEqual(device["visits"], 2)
                self.assertIn("last_departure", device)
                self.assertGreater(device["last_departure"], prior_dep)
                self.assertEqual(device["last_classified"], "none")
                self.assertGreater(device.get("pending_since", 0), 0)
                self.assertGreater(device.get("last_visit_notified", 0), 0)

                titles = [n["title"] for n in notifications]
                self.assertEqual(titles.count("Unidentified Wi-Fi device"), 1)
                self.assertEqual(titles.count("Wi-Fi devices needing review"), 1)
                self.assertEqual(review_values[-1], "Phone (visit 2)")

                log_lines = log_file.read_text().splitlines()
                self.assertEqual(sum("visit#2 " in line for line in log_lines), 1)
                self.assertEqual(sum("departure mac=" in line for line in log_lines), 1)
                self.assertEqual(
                    sum("digest sent: 1 pending" in line for line in log_lines), 1
                )

    def test_overlap_stalled_review_with_arrival_and_departure(self):
        entry = {
            "platform": "lan_presence",
            "unique_id": "02:ab:cd:00:00:01",
            "entity_id": ENTITY,
            "name": None,
            "labels": [],
        }
        review_lookup_entered = threading.Event()
        release_review_lookup = threading.Event()
        stalled_once = False
        req_lock = threading.Lock()
        notifications = []
        review_values = []
        errors = []

        def fake_ha_request(method, url, payload=None):
            nonlocal stalled_once
            assert_state_lock_not_held(self)
            if url in ("/api/template", "/api/states"):
                should_stall = False
                with req_lock:
                    if not stalled_once:
                        stalled_once = True
                        should_stall = True
                if should_stall:
                    review_lookup_entered.set()
                    self.assertTrue(
                        release_review_lookup.wait(timeout=3.0),
                        "Stalled review lookup was not released",
                    )
                return SimpleNamespace(status_code=200, text="[]", json=lambda: [])
            if url == "/api/services/notify/mobile_app_s23u":
                with req_lock:
                    notifications.append(payload)
                return SimpleNamespace(status_code=200, json=lambda: {})
            if url == "/api/services/input_text/set_value":
                with req_lock:
                    review_values.append(payload["value"])
                return SimpleNamespace(status_code=200, json=lambda: {})
            raise AssertionError(f"Unexpected HA request: {method} {url}")

        with TemporaryDirectory() as directory:
            state = Path(directory) / "state.json"
            log_file = Path(directory) / "events.log"
            prior_dep = int(time.time()) - visitor.NEW_VISIT_GAP - 60
            state.write_text(
                json.dumps(
                    {
                        "devices": {
                            MAC: {
                                "name": "Phone",
                                "entity": ENTITY,
                                "labels": [],
                                "visits": 1,
                                "first_seen": prior_dep - 60,
                                "last_seen": prior_dep - 10,
                                "last_departure": prior_dep,
                                "last_classified": "none",
                            }
                        },
                        "outbox_seq": 0,
                    }
                )
            )
            visitor.tracker_registry.cache_clear()
            self.addCleanup(visitor.tracker_registry.cache_clear)
            with (
                patch.object(visitor, "STATE_F", str(state)),
                patch.object(visitor, "LOG_F", str(log_file)),
                patch.object(visitor, "ha_ws", return_value=[entry]),
                patch.object(visitor, "ha_request", side_effect=fake_ha_request),
                patch("sys.stdout", new_callable=io.StringIO),
            ):

                def run_review():
                    try:
                        visitor.review()
                    except Exception as exc:
                        errors.append(exc)

                t = threading.Thread(target=run_review)
                t.start()
                self.assertTrue(
                    review_lookup_entered.wait(timeout=2.0),
                    "Review did not reach stalled HA lookup",
                )

                t0 = time.monotonic()
                visitor.arrival("02:ab:cd:00:00:01", "Phone")
                visitor.departure("02:ab:cd:00:00:01", "")
                elapsed = time.monotonic() - t0
                self.assertLess(
                    elapsed,
                    0.5,
                    f"arrival/departure blocked on stalled review: {elapsed:.3f}s",
                )

                release_review_lookup.set()
                t.join(timeout=3.0)
                self.assertFalse(t.is_alive())
                self.assertEqual(errors, [])

                device = json.loads(state.read_text())["devices"][MAC]
                self.assertEqual(device["visits"], 2)
                self.assertIn("last_departure", device)
                self.assertGreater(device["last_departure"], prior_dep)
                self.assertEqual(device["last_classified"], "none")
                self.assertGreater(device.get("pending_since", 0), 0)
                self.assertGreater(device.get("last_visit_notified", 0), 0)

                titles = [n["title"] for n in notifications]
                self.assertEqual(titles.count("Unidentified Wi-Fi device"), 1)
                self.assertEqual(titles.count("Wi-Fi devices needing review"), 1)
                self.assertEqual(review_values[-1], "Phone (visit 2)")

                log_lines = log_file.read_text().splitlines()
                self.assertEqual(sum("visit#2 " in line for line in log_lines), 1)
                self.assertEqual(sum("departure mac=" in line for line in log_lines), 1)
                self.assertEqual(
                    sum("digest sent: 1 pending" in line for line in log_lines), 1
                )
