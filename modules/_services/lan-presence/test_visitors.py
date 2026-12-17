import builtins
import io
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from types import ModuleType, SimpleNamespace
import unittest
from unittest.mock import patch

with patch.dict(
    sys.modules, {"jwt": ModuleType("jwt"), "requests": ModuleType("requests")}
):
    import tplink_visitors as visitor

MAC = "02-AB-CD-00-00-01"
ENTITY = "device_tracker.lan_device"


def _write_auth(cfg_dir: Path) -> Path:
    storage = cfg_dir / ".storage"
    storage.mkdir(exist_ok=True)
    auth_file = storage / "auth"
    auth_file.write_text(
        json.dumps(
            {
                "data": {
                    "users": [
                        {
                            "id": "u1",
                            "is_active": True,
                            "group_ids": ["system-admin"],
                        }
                    ],
                    "refresh_tokens": [
                        {"id": "rt1", "user_id": "u1", "jwt_key": "secret"}
                    ],
                }
            }
        )
    )
    return auth_file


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

    def test_arrival_uses_template_caches_auth_and_saves_once(self):
        entry = {
            "platform": "lan_presence",
            "unique_id": "02:ab:cd:00:00:01",
            "entity_id": ENTITY,
            "name": None,
            "labels": [],
        }
        template_payload = json.dumps(
            [
                {
                    "entity_id": "person.alice",
                    "friendly_name": "Alice",
                    "device_trackers": [ENTITY],
                }
            ]
        )

        with TemporaryDirectory() as directory:
            tmp = Path(directory)
            auth_file = _write_auth(tmp)
            state_file = tmp / "tplink_visitor_state.json"
            log_file = tmp / "tplink_visitor_events.log"

            events = []
            http_calls = []
            auth_reads = 0
            jwt_signs = 0
            save_calls = 0

            real_open = builtins.open

            def counting_open(file, mode="r", *args, **kwargs):
                nonlocal auth_reads
                if str(file) == str(auth_file):
                    auth_reads += 1
                return real_open(file, mode, *args, **kwargs)

            orig_save = visitor.save

            def counting_save(path, data):
                nonlocal save_calls
                if path == str(state_file):
                    save_calls += 1
                    events.append("save")
                return orig_save(path, data)

            def fake_request(method, url, headers=None, json=None, timeout=None):
                http_calls.append((method, url, json))
                if url.endswith("/api/template"):
                    return SimpleNamespace(status_code=200, text=template_payload)
                if "/api/services/notify/" in url:
                    events.append("notify")
                return SimpleNamespace(status_code=200, text="[]", json=lambda: [])

            def fake_jwt_encode(payload, key, algorithm=None):
                nonlocal jwt_signs
                jwt_signs += 1
                return "signed-token"

            stdout = io.StringIO()
            with (
                patch.object(visitor, "CFG", str(tmp)),
                patch.object(visitor, "STATE_F", str(state_file)),
                patch.object(visitor, "LOG_F", str(log_file)),
                patch.object(visitor, "ha_ws", return_value=[entry]),
                patch.object(visitor, "save", side_effect=counting_save),
                patch.object(
                    visitor.requests, "request", side_effect=fake_request, create=True
                ),
                patch.object(
                    visitor.jwt, "encode", side_effect=fake_jwt_encode, create=True
                ),
                patch("builtins.open", side_effect=counting_open),
                patch("sys.stdout", stdout),
            ):
                visitor.arrival("02:ab:cd:00:00:01", "AlicePhone")

            template_calls = [c for c in http_calls if c[1].endswith("/api/template")]
            states_calls = [c for c in http_calls if c[1].endswith("/api/states")]
            review_calls = [
                c
                for c in http_calls
                if c[1].endswith("/api/services/input_text/set_value")
            ]
            self.assertEqual(len(template_calls), 1)
            self.assertEqual(template_calls[0][0], "POST")
            self.assertEqual(
                template_calls[0][2], {"template": visitor.PERSON_TEMPLATE}
            )
            self.assertEqual(len(states_calls), 0)
            self.assertEqual(len(review_calls), 1)
            self.assertEqual(
                review_calls[0][2],
                {"entity_id": "input_text.tptk_review", "value": "clear"},
            )
            self.assertEqual(auth_reads, 1)
            self.assertEqual(jwt_signs, 1)
            self.assertEqual(save_calls, 1)
            self.assertEqual(events, ["save", "notify"])
            self.assertEqual(
                json.loads(stdout.getvalue()),
                {"visit": True, "visits": 1, "classified": "family"},
            )
            saved = json.loads(state_file.read_text())["devices"][MAC]
            self.assertEqual(saved["visits"], 1)
            self.assertEqual(saved["last_classified"], "family")

    def test_arrival_persists_state_before_notify_failure(self):
        entry = {
            "platform": "lan_presence",
            "unique_id": "02:ab:cd:00:00:01",
            "entity_id": ENTITY,
            "name": None,
            "labels": [],
        }
        with TemporaryDirectory() as directory:
            tmp = Path(directory)
            state_file = tmp / "state.json"
            log_file = tmp / "events.log"
            with (
                patch.object(visitor, "STATE_F", str(state_file)),
                patch.object(visitor, "LOG_F", str(log_file)),
                patch.object(visitor, "ha_ws", return_value=[entry]),
                patch.object(visitor, "person_map", return_value={ENTITY: "Alice"}),
                patch.object(visitor, "notify", side_effect=TimeoutError("timeout")),
                patch.object(visitor, "set_state"),
            ):
                with self.assertRaises(TimeoutError):
                    visitor.arrival("02:ab:cd:00:00:01", "AlicePhone")
            saved = json.loads(state_file.read_text())["devices"][MAC]
            self.assertEqual(saved["visits"], 1)
            self.assertEqual(saved["last_classified"], "family")

    def test_person_map_fallback_on_template_errors(self):
        states_response = [
            {
                "entity_id": "sensor.temp",
                "attributes": {"friendly_name": "Temp"},
            },
            {
                "entity_id": "person.alice",
                "attributes": {
                    "friendly_name": "Alice",
                    "device_trackers": [ENTITY],
                },
            },
        ]

        for label, template_resp in (
            ("non_200", SimpleNamespace(status_code=500, text="server error")),
            ("invalid_json", SimpleNamespace(status_code=200, text="{not valid json")),
        ):
            with self.subTest(case=label):
                _clear_caches()
                calls = []

                def fake_ha_request(method, url, payload=None):
                    calls.append((method, url))
                    if url == "/api/template":
                        return template_resp
                    if url == "/api/states":
                        return SimpleNamespace(
                            status_code=200, json=lambda: states_response
                        )
                    raise AssertionError(f"Unexpected request: {method} {url}")

                with patch.object(visitor, "ha_request", side_effect=fake_ha_request):
                    result = visitor.person_map()
                    # Second call hits cache without issuing another request.
                    cached = visitor.person_map()

                self.assertEqual(result, {ENTITY: "Alice"})
                self.assertEqual(cached, result)
                self.assertEqual(
                    calls, [("POST", "/api/template"), ("GET", "/api/states")]
                )

    def test_person_map_logs_once_when_both_endpoints_fail(self):
        with TemporaryDirectory() as directory:
            log_file = Path(directory) / "events.log"
            calls = []

            def fake_ha_request(method, url, payload=None):
                calls.append((method, url))
                if url == "/api/template":
                    return SimpleNamespace(status_code=500, text="err")
                return SimpleNamespace(status_code=503, text="unavailable")

            with (
                patch.object(visitor, "LOG_F", str(log_file)),
                patch.object(visitor, "ha_request", side_effect=fake_ha_request),
            ):
                result = visitor.person_map()

            self.assertEqual(result, {})
            self.assertEqual(calls, [("POST", "/api/template"), ("GET", "/api/states")])
            lines = log_file.read_text().splitlines()
            self.assertEqual(len(lines), 1)
            self.assertIn("person lookup failed: RuntimeError", lines[0])

    def test_classify_and_mark_visitor_save_state_once(self):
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
                                "visits": 4,
                                "first_seen": 100,
                                "pending_since": 200,
                            }
                        }
                    }
                )
            )
            save_calls = 0
            orig_save = visitor.save

            def counting_save(path, data):
                nonlocal save_calls
                if path == str(state):
                    save_calls += 1
                return orig_save(path, data)

            review_values = []
            with (
                patch.object(visitor, "STATE_F", str(state)),
                patch.object(visitor, "ha_ws", side_effect=ha_ws),
                patch.object(visitor, "person_map", return_value={}),
                patch.object(visitor, "save", side_effect=counting_save),
                patch.object(
                    visitor,
                    "set_state",
                    side_effect=lambda ent, val: review_values.append((ent, val)),
                ),
                patch.object(visitor, "clear_prompt"),
                patch("sys.stdout", new_callable=io.StringIO),
            ):
                visitor.classify("name", "02ABCD000001", "Guest phone")
                self.assertEqual(save_calls, 1)
                dev = json.loads(state.read_text())["devices"][MAC]
                self.assertEqual(dev["visits"], 4)
                self.assertEqual(dev["first_seen"], 100)
                self.assertEqual(dev["labels"], [visitor.VISITOR_LABEL])
                self.assertEqual(dev["last_classified"], "visitor")
                self.assertNotIn("pending_since", dev)

                save_calls = 0
                visitor.classify("ignore", "02ABCD000001")
                self.assertEqual(save_calls, 1)
                dev = json.loads(state.read_text())["devices"][MAC]
                self.assertEqual(dev["visits"], 4)
                self.assertEqual(dev["labels"], [visitor.IGNORED_LABEL])
                self.assertEqual(dev["last_classified"], "ignored")

                save_calls = 0
                visitor.mark_visitor("02ABCD000001")
                self.assertEqual(save_calls, 1)
                dev = json.loads(state.read_text())["devices"][MAC]
                self.assertEqual(dev["visits"], 4)
                self.assertEqual(dev["first_seen"], 100)
                self.assertEqual(dev["labels"], [visitor.VISITOR_LABEL])
                self.assertEqual(dev["last_classified"], "visitor")

            self.assertEqual(
                review_values,
                [
                    ("input_text.tptk_review", "clear"),
                    ("input_text.tptk_review", "clear"),
                    ("input_text.tptk_review", "clear"),
                ],
            )

    def test_log_appends_without_rewriting_and_compacts_over_threshold(self):
        with TemporaryDirectory() as directory:
            log_file = Path(directory) / "tplink_visitor_events.log"
            seed_lines = [
                f"2026-12-17 12:00:00 visit#1 entity=device_tracker.d{i} mac=…00-01 class=none name=Dev{i}"
                for i in range(visitor.MAX_LOG)
            ]
            log_file.write_text("\n".join(seed_lines) + "\n")
            self.assertLess(log_file.stat().st_size, visitor.MAX_LOG_BYTES)

            modes = []
            real_open = builtins.open

            def spy_open(file, mode="r", *args, **kwargs):
                if str(file) in (str(log_file), str(log_file) + ".tmp"):
                    modes.append((str(file), mode))
                return real_open(file, mode, *args, **kwargs)

            with (
                patch.object(visitor, "LOG_F", str(log_file)),
                patch("builtins.open", side_effect=spy_open),
            ):
                for i in range(50):
                    visitor.log(f"event #{i}")

            self.assertEqual(modes, [(str(log_file), "a")] * 50)
            lines = log_file.read_text().splitlines()
            self.assertEqual(len(lines), visitor.MAX_LOG + 50)
            self.assertTrue(lines[-1].endswith(" event #49"))

            # Exceed MAX_LOG_BYTES and verify compaction trims back to MAX_LOG lines.
            big_lines = [
                f"2026-12-17 12:00:00 padding-{i:05d} " + ("x" * 160)
                for i in range(visitor.MAX_LOG + 500)
            ]
            log_file.write_text("\n".join(big_lines) + "\n")
            self.assertGreater(log_file.stat().st_size, visitor.MAX_LOG_BYTES)

            with patch.object(visitor, "LOG_F", str(log_file)):
                visitor.log("post-compaction")

            compacted = log_file.read_text().splitlines()
            self.assertEqual(len(compacted), visitor.MAX_LOG)
            self.assertTrue(compacted[-1].endswith(" post-compaction"))

    def test_arrival_benchmark_500_states_and_4000_log_lines(self):
        all_states = [
            {
                "entity_id": "person.alice",
                "state": "home",
                "attributes": {
                    "friendly_name": "Alice",
                    "device_trackers": [ENTITY],
                },
            }
        ] + [
            {
                "entity_id": f"sensor.dummy_{i}",
                "state": str(i),
                "attributes": {
                    "friendly_name": f"Dummy {i}",
                    "extra": "x" * 120,
                },
            }
            for i in range(500)
        ]
        all_states_json = json.dumps(all_states)
        template_json = json.dumps(
            [
                {
                    "entity_id": "person.alice",
                    "friendly_name": "Alice",
                    "device_trackers": [ENTITY],
                }
            ]
        )
        entry = {
            "platform": "lan_presence",
            "unique_id": "02:ab:cd:00:00:01",
            "entity_id": ENTITY,
            "name": None,
            "labels": [],
        }

        with TemporaryDirectory() as directory:
            tmp = Path(directory)
            auth_file = _write_auth(tmp)
            state_file = tmp / "tplink_visitor_state.json"
            log_file = tmp / "tplink_visitor_events.log"
            log_file.write_text(
                "\n".join(
                    f"2026-12-17 12:00:00 visit#1 entity=device_tracker.d{i} mac=…00-01 class=none name=Dev{i}"
                    for i in range(4000)
                )
                + "\n"
            )

            bytes_parsed = 0
            disk_bytes_written = 0
            auth_reads = 0
            jwt_signs = 0
            state_saves = 0
            http_urls = []

            real_open = builtins.open

            def tracked_open(file, mode="r", *args, **kwargs):
                nonlocal auth_reads
                f = real_open(file, mode, *args, **kwargs)
                if str(file) == str(auth_file):
                    auth_reads += 1
                if "w" in mode or "a" in mode:
                    orig_write = f.write

                    def counted_write(s):
                        nonlocal disk_bytes_written
                        disk_bytes_written += len(
                            s.encode("utf-8") if isinstance(s, str) else s
                        )
                        return orig_write(s)

                    f.write = counted_write
                return f

            orig_save = visitor.save

            def counted_save(path, data):
                nonlocal state_saves
                if path == str(state_file):
                    state_saves += 1
                return orig_save(path, data)

            def fake_request(method, url, headers=None, json=None, timeout=None):
                nonlocal bytes_parsed
                http_urls.append((method, url))
                if url.endswith("/api/states"):
                    bytes_parsed += len(all_states_json.encode("utf-8"))
                    return SimpleNamespace(
                        status_code=200,
                        text=all_states_json,
                        json=lambda: __import__("json").loads(all_states_json),
                    )
                if url.endswith("/api/template"):
                    bytes_parsed += len(template_json.encode("utf-8"))
                    return SimpleNamespace(status_code=200, text=template_json)
                return SimpleNamespace(status_code=200, text="[]", json=lambda: [])

            def fake_jwt_encode(payload, key, algorithm=None):
                nonlocal jwt_signs
                jwt_signs += 1
                return "fake-jwt"

            with (
                patch.object(visitor, "CFG", str(tmp)),
                patch.object(visitor, "STATE_F", str(state_file)),
                patch.object(visitor, "LOG_F", str(log_file)),
                patch.object(visitor, "ha_ws", return_value=[entry]),
                patch.object(visitor, "save", side_effect=counted_save),
                patch.object(
                    visitor.requests, "request", side_effect=fake_request, create=True
                ),
                patch.object(
                    visitor.jwt, "encode", side_effect=fake_jwt_encode, create=True
                ),
                patch("builtins.open", side_effect=tracked_open),
                patch("sys.stdout", new_callable=io.StringIO),
            ):
                visitor.arrival("02:ab:cd:00:00:01", "AlicePhone")

            self.assertEqual([u for u in http_urls if u[1].endswith("/api/states")], [])
            self.assertEqual(
                len([u for u in http_urls if u[1].endswith("/api/template")]), 1
            )
            self.assertLess(bytes_parsed, 1024)
            self.assertEqual(auth_reads, 1)
            self.assertEqual(jwt_signs, 1)
            self.assertEqual(state_saves, 1)
            self.assertLess(disk_bytes_written, 2048)
