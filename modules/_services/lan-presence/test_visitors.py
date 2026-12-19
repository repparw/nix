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
    with open(visitor.STATE_F + ".lock", "a") as fd:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            testcase.fail("State lock LOCK_EX is held during network call")
        else:
            fcntl.flock(fd, fcntl.LOCK_UN)


def _registry_entry(mac="02:ab:cd:00:00:01", entity_id=ENTITY):
    return {
        "platform": "lan_presence",
        "unique_id": mac,
        "entity_id": entity_id,
        "name": None,
        "labels": [],
    }


class VisitorTest(unittest.TestCase):
    def setUp(self):
        visitor.tracker_registry.cache_clear()
        self.addCleanup(visitor.tracker_registry.cache_clear)

    def test_reply_uses_live_registry_and_keeps_existing_visit_count(self):
        entry = _registry_entry()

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
        entry = _registry_entry()
        calls = []

        def ha_ws(payload):
            assert_state_lock_not_held(self)
            calls.append(("ws", payload["type"]))
            if payload["type"] == "config/entity_registry/list":
                return [entry.copy()]
            entry.update(
                name=payload.get("name", entry["name"]), labels=payload["labels"]
            )
            return {}

        def ha_request(method, url, payload=None):
            assert_state_lock_not_held(self)
            calls.append(("http", method, url))
            data = [] if url in ("/api/template", "/api/states") else {}
            return SimpleNamespace(
                status_code=200, text=json.dumps(data), json=lambda: data
            )

        with TemporaryDirectory() as directory:
            with (
                patch.object(visitor, "STATE_F", str(Path(directory) / "state.json")),
                patch.object(visitor, "LOG_F", str(Path(directory) / "events.log")),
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

        self.assertTrue(any(c[0] == "ws" for c in calls))
        self.assertTrue(any(c[0] == "http" for c in calls))

    def test_overlap_arrival_departure_and_review_during_stalled_ha(self):
        entry = _registry_entry()
        stalled = threading.Event()
        release = threading.Event()
        stalled_once = False
        lock = threading.Lock()
        notifications, review_values, errors = [], [], []

        def ha_request(method, url, payload=None):
            nonlocal stalled_once
            assert_state_lock_not_held(self)
            if url in ("/api/template", "/api/states"):
                with lock:
                    should_stall = not stalled_once
                    stalled_once = True
                if should_stall:
                    stalled.set()
                    self.assertTrue(release.wait(timeout=3.0))
                return SimpleNamespace(status_code=200, text="[]", json=lambda: [])
            with lock:
                if url == "/api/services/notify/mobile_app_s23u":
                    notifications.append(payload)
                elif url == "/api/services/input_text/set_value":
                    review_values.append(payload["value"])
            return SimpleNamespace(status_code=200, text="{}", json=lambda: {})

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
                        }
                    }
                )
            )
            with (
                patch.object(visitor, "STATE_F", str(state)),
                patch.object(visitor, "LOG_F", str(log_file)),
                patch.object(visitor, "ha_ws", return_value=[entry]),
                patch.object(visitor, "ha_request", side_effect=ha_request),
                patch("sys.stdout", new_callable=io.StringIO),
            ):

                def run_arrival():
                    try:
                        visitor.arrival("02:ab:cd:00:00:01", "Phone")
                    except Exception as exc:
                        errors.append(exc)

                t = threading.Thread(target=run_arrival)
                t.start()
                self.assertTrue(stalled.wait(timeout=2.0))

                t0 = time.monotonic()
                visitor.departure("02:ab:cd:00:00:01", "")
                visitor.review()
                self.assertLess(time.monotonic() - t0, 0.5)

                release.set()
                t.join(timeout=3.0)
                self.assertEqual(errors, [])

            device = json.loads(state.read_text())["devices"][MAC]
            self.assertEqual(device["visits"], 2)
            self.assertGreater(device.get("last_departure", 0), prior_dep)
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

    def test_concurrent_arrival_and_classify_preserve_state(self):
        entries = [_registry_entry(), _registry_entry("02:ab:cd:00:00:02", ENTITY_2)]
        lock = threading.Lock()
        notify_entered = threading.Event()
        release_notify = threading.Event()
        notifications, errors = [], []

        def ha_ws(payload):
            with lock:
                if payload["type"] == "config/entity_registry/list":
                    return [e.copy() for e in entries]
                for e in entries:
                    if e["entity_id"] == payload["entity_id"]:
                        e.update(
                            name=payload.get("name", e["name"]),
                            labels=payload["labels"],
                        )
            return {}

        def notify(title, message, actions=None, tag=None):
            with lock:
                notifications.append((title, tag))
            notify_entered.set()
            self.assertTrue(release_notify.wait(timeout=3.0))
            return True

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
            with (
                patch.object(visitor, "STATE_F", str(state)),
                patch.object(visitor, "LOG_F", str(Path(directory) / "events.log")),
                patch.object(visitor, "ha_ws", side_effect=ha_ws),
                patch.object(visitor, "person_map", return_value={}),
                patch.object(visitor, "notify", side_effect=notify),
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
                self.assertTrue(notify_entered.wait(timeout=2.0))

                t0 = time.monotonic()
                visitor.arrival("02:ab:cd:00:00:02", "Second phone")
                visitor.classify("name", "02ABCD000001", "Guest phone")
                visitor.snapshot()
                self.assertLess(time.monotonic() - t0, 0.5)

                release_notify.set()
                t.join(timeout=3.0)
                self.assertEqual(errors, [])

            devices = json.loads(state.read_text())["devices"]
            self.assertEqual(devices[MAC]["assigned_name"], "Guest phone")
            self.assertEqual(devices[MAC]["last_classified"], "visitor")
            self.assertEqual(devices[MAC]["visits"], 3)
            self.assertEqual(devices[MAC]["labels"], [visitor.VISITOR_LABEL])
            self.assertNotIn("pending_since", devices[MAC])
            self.assertEqual(devices[MAC_2]["visits"], 1)
            self.assertEqual(len(notifications), 1)

    def test_concurrent_log_preserves_all_lines(self):
        with TemporaryDirectory() as directory:
            log_file = Path(directory) / "events.log"
            errors = []

            with patch.object(visitor, "LOG_F", str(log_file)):

                def writer(tid):
                    try:
                        for i in range(25):
                            visitor.log(f"worker={tid} seq={i}")
                    except Exception as exc:
                        errors.append(exc)

                threads = [threading.Thread(target=writer, args=(i,)) for i in range(8)]
                for t in threads:
                    t.start()
                for t in threads:
                    t.join(timeout=5.0)

            self.assertEqual(errors, [])
            lines = log_file.read_text().splitlines()
            expected = {f"worker={t} seq={i}" for t in range(8) for i in range(25)}
            self.assertEqual({line.split(" ", 2)[2] for line in lines}, expected)

    def test_arrival_lock2_preserves_concurrent_classify_labels(self):
        entries = [_registry_entry(), _registry_entry("02:ab:cd:00:00:02", ENTITY_2)]
        lock = threading.Lock()
        stalled = threading.Event()
        release = threading.Event()
        stalled_once = False
        errors = []

        def ha_ws(payload):
            with lock:
                if payload["type"] == "config/entity_registry/list":
                    return [e.copy() for e in entries]
                for e in entries:
                    if e["entity_id"] == payload["entity_id"]:
                        e.update(
                            name=payload.get("name", e["name"]),
                            labels=payload["labels"],
                        )
            return {}

        def person_map():
            nonlocal stalled_once
            with lock:
                should_stall = not stalled_once
                stalled_once = True
            if should_stall:
                stalled.set()
                self.assertTrue(release.wait(timeout=3.0))
            return {}

        with TemporaryDirectory() as directory:
            state = Path(directory) / "state.json"
            state.write_text(
                json.dumps(
                    {
                        "devices": {
                            MAC: {"name": "Phone", "visits": 2, "labels": []},
                            MAC_2: {"name": "Second phone", "visits": 1, "labels": []},
                        }
                    }
                )
            )
            with (
                patch.object(visitor, "STATE_F", str(state)),
                patch.object(visitor, "LOG_F", str(Path(directory) / "events.log")),
                patch.object(visitor, "ha_ws", side_effect=ha_ws),
                patch.object(visitor, "person_map", side_effect=person_map),
                patch.object(visitor, "notify", return_value=True),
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
                self.assertTrue(stalled.wait(timeout=2.0))

                visitor.classify("name", "02ABCD000001", "Guest phone")
                visitor.classify("ignore", "02ABCD000002")

                release.set()
                t.join(timeout=3.0)
                self.assertEqual(errors, [])

            devices = json.loads(state.read_text())["devices"]
            self.assertEqual(devices[MAC]["labels"], [visitor.VISITOR_LABEL])
            self.assertEqual(devices[MAC]["last_classified"], "visitor")
            self.assertEqual(devices[MAC_2]["labels"], [visitor.IGNORED_LABEL])
            self.assertEqual(devices[MAC_2]["last_classified"], "ignored")
