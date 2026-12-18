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


DEFAULT_REGISTRY_ENTRY = {
    "platform": "lan_presence",
    "unique_id": "02:ab:cd:00:00:01",
    "entity_id": ENTITY,
    "name": None,
    "labels": [],
}

DEFAULT_TEMPLATE_ITEMS = [
    {
        "entity_id": "person.alice",
        "friendly_name": "Alice",
        "device_trackers": [ENTITY],
    }
]

DEFAULT_STATES_RESPONSE = [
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

TEMPLATE_FAILURE_FIXTURES = {
    "non_200": lambda: SimpleNamespace(status_code=500, text="server error"),
    "invalid_json": lambda: SimpleNamespace(status_code=200, text="{not valid json"),
    "malformed_payload": lambda: SimpleNamespace(
        status_code=200, text=json.dumps({"entity_id": "person.alice"})
    ),
    "bad_trackers": lambda: SimpleNamespace(
        status_code=200,
        text=json.dumps(
            [
                {
                    "entity_id": "person.alice",
                    "friendly_name": "Alice",
                    "device_trackers": "not-a-list",
                }
            ]
        ),
    ),
    "request_error": lambda: (_ for _ in ()).throw(
        TimeoutError("template endpoint timed out")
    ),
}


def _make_template_failure_request(
    failure_kind="non_200",
    states_response=None,
    calls=None,
    events=None,
):
    """Build a fake requests.request handler whose /api/template fails via fixture."""
    factory = TEMPLATE_FAILURE_FIXTURES[failure_kind]
    states_payload = (
        DEFAULT_STATES_RESPONSE if states_response is None else states_response
    )

    def fake_request(method, url, headers=None, json=None, timeout=None):
        if calls is not None:
            calls.append((method, url, json))
        if url.endswith("/api/template"):
            return factory()
        if url.endswith("/api/states"):
            return SimpleNamespace(
                status_code=200,
                text="[]",
                json=lambda: states_payload,
            )
        if events is not None and "/api/services/notify/" in url:
            events.append("notify")
        return SimpleNamespace(status_code=200, text="[]", json=lambda: [])

    return fake_request


def _log_messages(log_file: Path) -> list[str]:
    """Strip the leading 'YYYY-MM-DD HH:MM:SS ' timestamp from event-log lines."""
    if not log_file.exists():
        return []
    return [line.split(" ", 2)[2] for line in log_file.read_text().splitlines()]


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


class TemplateFallbackTest(unittest.TestCase):
    """Tests template querying and /api/states fallback in isolation."""

    def setUp(self):
        _clear_caches()
        self.addCleanup(_clear_caches)

    def test_person_map_from_template_parses_person_items(self):
        payload = json.dumps(
            [
                {
                    "entity_id": "sensor.ignored",
                    "friendly_name": "Sensor",
                    "device_trackers": ["device_tracker.ignored"],
                },
                {
                    "entity_id": "person.alice",
                    "friendly_name": "Alice",
                    "device_trackers": [ENTITY],
                },
                {
                    "entity_id": "person.bob",
                    "friendly_name": "",
                    "device_trackers": ["device_tracker.bob_phone"],
                },
            ]
        )
        calls = []

        def fake_ha_request(method, url, payload_arg=None):
            calls.append((method, url, payload_arg))
            return SimpleNamespace(status_code=200, text=payload)

        with patch.object(visitor, "ha_request", side_effect=fake_ha_request):
            result = visitor.person_map_from_template()

        self.assertEqual(
            result,
            {ENTITY: "Alice", "device_tracker.bob_phone": "bob"},
        )
        self.assertEqual(
            calls,
            [("POST", "/api/template", {"template": visitor.PERSON_TEMPLATE})],
        )

    def test_person_map_from_states_parses_person_entities(self):
        calls = []

        def fake_ha_request(method, url, payload_arg=None):
            calls.append((method, url))
            return SimpleNamespace(
                status_code=200, json=lambda: DEFAULT_STATES_RESPONSE
            )

        with patch.object(visitor, "ha_request", side_effect=fake_ha_request):
            result = visitor.person_map_from_states()

        self.assertEqual(result, {ENTITY: "Alice"})
        self.assertEqual(calls, [("GET", "/api/states")])

    def test_person_map_uses_template_and_caches_result(self):
        calls = []
        template_text = json.dumps(DEFAULT_TEMPLATE_ITEMS)

        def fake_ha_request(method, url, payload_arg=None):
            calls.append((method, url))
            if url == "/api/template":
                return SimpleNamespace(status_code=200, text=template_text)
            raise AssertionError(f"Unexpected fallback request: {method} {url}")

        with patch.object(visitor, "ha_request", side_effect=fake_ha_request):
            first = visitor.person_map()
            second = visitor.person_map()

        self.assertEqual(first, {ENTITY: "Alice"})
        self.assertEqual(second, first)
        self.assertEqual(calls, [("POST", "/api/template")])

    def test_person_map_fallback_on_template_failure_fixtures(self):
        for label in TEMPLATE_FAILURE_FIXTURES:
            with self.subTest(fixture=label):
                _clear_caches()
                calls = []
                fake_req = _make_template_failure_request(
                    failure_kind=label, calls=calls
                )
                with TemporaryDirectory() as directory:
                    log_file = Path(directory) / "events.log"
                    with (
                        patch.object(visitor, "LOG_F", str(log_file)),
                        patch.object(
                            visitor,
                            "ha_request",
                            side_effect=lambda m, u, p=None: fake_req(m, u, json=p),
                        ),
                    ):
                        result = visitor.person_map()
                        cached = visitor.person_map()

                    self.assertEqual(result, {ENTITY: "Alice"})
                    self.assertEqual(cached, result)
                    self.assertEqual(
                        [(m, u) for m, u, _ in calls],
                        [("POST", "/api/template"), ("GET", "/api/states")],
                    )
                    self.assertEqual(_log_messages(log_file), [])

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
            self.assertEqual(
                _log_messages(log_file), ["person lookup failed: RuntimeError"]
            )


class IoCoalescingTest(unittest.TestCase):
    """Tests state-write coalescing, auth caching, and append-only logging in isolation."""

    def setUp(self):
        _clear_caches()
        self.addCleanup(_clear_caches)

    def test_ha_token_caches_auth_read_and_jwt_sign(self):
        with TemporaryDirectory() as directory:
            tmp = Path(directory)
            auth_file = _write_auth(tmp)
            auth_reads = 0
            jwt_signs = 0
            real_open = builtins.open

            def counting_open(file, mode="r", *args, **kwargs):
                nonlocal auth_reads
                if str(file) == str(auth_file):
                    auth_reads += 1
                return real_open(file, mode, *args, **kwargs)

            def fake_jwt_encode(payload, key, algorithm=None):
                nonlocal jwt_signs
                jwt_signs += 1
                return "signed-token"

            with (
                patch.object(visitor, "CFG", str(tmp)),
                patch.object(
                    visitor.jwt, "encode", side_effect=fake_jwt_encode, create=True
                ),
                patch("builtins.open", side_effect=counting_open),
            ):
                t1 = visitor.ha_token()
                t2 = visitor.ha_token()
                t3 = visitor.ha_token()

            self.assertEqual((t1, t2, t3), ("signed-token",) * 3)
            self.assertEqual(auth_reads, 1)
            self.assertEqual(jwt_signs, 1)

    def test_arrival_saves_once_before_notify_and_syncs_review_helper(self):
        with TemporaryDirectory() as directory:
            tmp = Path(directory)
            state_file = tmp / "tplink_visitor_state.json"
            log_file = tmp / "tplink_visitor_events.log"
            events = []
            save_calls = 0
            review_calls = []
            orig_save = visitor.save

            def counting_save(path, data):
                nonlocal save_calls
                if path == str(state_file):
                    save_calls += 1
                    events.append("save")
                return orig_save(path, data)

            def fake_notify(title, message, actions=None, tag=None):
                events.append("notify")
                return True

            def fake_set_state(entity, value):
                events.append("set_state")
                review_calls.append((entity, value))

            stdout = io.StringIO()
            with (
                patch.object(visitor, "STATE_F", str(state_file)),
                patch.object(visitor, "LOG_F", str(log_file)),
                patch.object(visitor, "ha_ws", return_value=[DEFAULT_REGISTRY_ENTRY]),
                patch.object(visitor, "person_map", return_value={ENTITY: "Alice"}),
                patch.object(visitor, "save", side_effect=counting_save),
                patch.object(visitor, "notify", side_effect=fake_notify),
                patch.object(visitor, "set_state", side_effect=fake_set_state),
                patch("sys.stdout", stdout),
            ):
                visitor.arrival("02:ab:cd:00:00:01", "AlicePhone")

            self.assertEqual(save_calls, 1)
            self.assertEqual(events, ["save", "notify", "set_state"])
            self.assertEqual(review_calls, [("input_text.tptk_review", "clear")])
            self.assertEqual(
                json.loads(stdout.getvalue()),
                {"visit": True, "visits": 1, "classified": "family"},
            )

    def test_arrival_persists_state_before_notify_failure(self):
        with TemporaryDirectory() as directory:
            tmp = Path(directory)
            state_file = tmp / "state.json"
            log_file = tmp / "events.log"
            with (
                patch.object(visitor, "STATE_F", str(state_file)),
                patch.object(visitor, "LOG_F", str(log_file)),
                patch.object(visitor, "ha_ws", return_value=[DEFAULT_REGISTRY_ENTRY]),
                patch.object(visitor, "person_map", return_value={ENTITY: "Alice"}),
                patch.object(visitor, "notify", side_effect=TimeoutError("timeout")),
                patch.object(visitor, "set_state"),
            ):
                with self.assertRaises(TimeoutError):
                    visitor.arrival("02:ab:cd:00:00:01", "AlicePhone")
            saved = json.loads(state_file.read_text())["devices"][MAC]
            self.assertEqual(saved["visits"], 1)
            self.assertEqual(saved["last_classified"], "family")

    def test_classify_and_mark_visitor_save_state_once(self):
        entry = DEFAULT_REGISTRY_ENTRY.copy()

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


class CombinedPresenceBehaviorTest(unittest.TestCase):
    """Checks template/fallback, I/O coalescing, arrival/departure ordering, and event-log together."""

    def setUp(self):
        _clear_caches()
        self.addCleanup(_clear_caches)

    def _run_arrival_departure_sequence(self, template_failure=None):
        """Run arrival -> departure -> short flap -> departure -> new visit and return diagnostics."""
        template_payload = json.dumps(DEFAULT_TEMPLATE_ITEMS)

        with TemporaryDirectory() as directory:
            tmp = Path(directory)
            auth_file = _write_auth(tmp)
            state_file = tmp / "tplink_visitor_state.json"
            log_file = tmp / "tplink_visitor_events.log"

            http_calls = []
            events = []
            auth_reads = 0
            jwt_signs = 0
            save_counts = []
            outputs = []
            now_ref = [1_000_000]

            real_open = builtins.open

            def counting_open(file, mode="r", *args, **kwargs):
                nonlocal auth_reads
                if str(file) == str(auth_file):
                    auth_reads += 1
                return real_open(file, mode, *args, **kwargs)

            orig_save = visitor.save
            current_saves = [0]

            def counting_save(path, data):
                if path == str(state_file):
                    current_saves[0] += 1
                    events.append("save")
                return orig_save(path, data)

            if template_failure is not None:
                fake_request = _make_template_failure_request(
                    failure_kind=template_failure,
                    calls=http_calls,
                    events=events,
                )
            else:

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

            with (
                patch.object(visitor, "CFG", str(tmp)),
                patch.object(visitor, "STATE_F", str(state_file)),
                patch.object(visitor, "LOG_F", str(log_file)),
                patch.object(visitor, "ha_ws", return_value=[DEFAULT_REGISTRY_ENTRY]),
                patch.object(visitor, "save", side_effect=counting_save),
                patch.object(
                    visitor.requests, "request", side_effect=fake_request, create=True
                ),
                patch.object(
                    visitor.jwt, "encode", side_effect=fake_jwt_encode, create=True
                ),
                patch.object(visitor.time, "time", side_effect=lambda: now_ref[0]),
                patch("builtins.open", side_effect=counting_open),
            ):
                # 1) Initial arrival -> visit #1
                current_saves[0] = 0
                stdout = io.StringIO()
                with patch("sys.stdout", stdout):
                    visitor.arrival("02:ab:cd:00:00:01", "AlicePhone")
                outputs.append(json.loads(stdout.getvalue()))
                save_counts.append(("arrival_1", current_saves[0]))
                state_after_arrival_1 = json.loads(state_file.read_text())["devices"][
                    MAC
                ]

                # 2) Departure at +100s
                now_ref[0] += 100
                current_saves[0] = 0
                visitor.departure("02:ab:cd:00:00:01", "")
                save_counts.append(("departure_1", current_saves[0]))
                state_after_departure_1 = json.loads(state_file.read_text())["devices"][
                    MAC
                ]

                # 3) Short router flap at +100s (< NEW_VISIT_GAP) -> continues visit #1
                _clear_caches()
                now_ref[0] += 100
                current_saves[0] = 0
                stdout = io.StringIO()
                with patch("sys.stdout", stdout):
                    visitor.arrival("02:ab:cd:00:00:01", "AlicePhone")
                outputs.append(json.loads(stdout.getvalue()))
                save_counts.append(("flap_arrival", current_saves[0]))
                state_after_flap = json.loads(state_file.read_text())["devices"][MAC]

                # 4) Departure at +100s
                now_ref[0] += 100
                current_saves[0] = 0
                visitor.departure("02:ab:cd:00:00:01", "")
                save_counts.append(("departure_2", current_saves[0]))

                # 5) Arrival after NEW_VISIT_GAP -> visit #2
                _clear_caches()
                now_ref[0] += visitor.NEW_VISIT_GAP
                current_saves[0] = 0
                stdout = io.StringIO()
                with patch("sys.stdout", stdout):
                    visitor.arrival("02:ab:cd:00:00:01", "AlicePhone")
                outputs.append(json.loads(stdout.getvalue()))
                save_counts.append(("arrival_2", current_saves[0]))
                state_after_arrival_2 = json.loads(state_file.read_text())["devices"][
                    MAC
                ]

            return {
                "http_calls": http_calls,
                "events": events,
                "auth_reads": auth_reads,
                "jwt_signs": jwt_signs,
                "save_counts": save_counts,
                "outputs": outputs,
                "log_messages": _log_messages(log_file),
                "state_after_arrival_1": state_after_arrival_1,
                "state_after_departure_1": state_after_departure_1,
                "state_after_flap": state_after_flap,
                "state_after_arrival_2": state_after_arrival_2,
            }

    def test_arrival_departure_ordering_and_event_log_with_template(self):
        result = self._run_arrival_departure_sequence(template_failure=None)

        template_calls = [
            c for c in result["http_calls"] if c[1].endswith("/api/template")
        ]
        states_calls = [c for c in result["http_calls"] if c[1].endswith("/api/states")]
        self.assertEqual(len(template_calls), 3)
        self.assertEqual(len(states_calls), 0)
        # 3 fresh arrival invocations -> 1 auth read / JWT sign per invocation
        self.assertEqual(result["auth_reads"], 3)
        self.assertEqual(result["jwt_signs"], 3)
        self.assertEqual(
            result["save_counts"],
            [
                ("arrival_1", 1),
                ("departure_1", 1),
                ("flap_arrival", 1),
                ("departure_2", 1),
                ("arrival_2", 1),
            ],
        )
        self.assertEqual(
            result["events"],
            ["save", "notify", "save", "save", "save", "save", "notify"],
        )
        self.assertEqual(
            result["outputs"],
            [
                {"visit": True, "visits": 1, "classified": "family"},
                {"visit": False, "visits": 1, "classified": "family"},
                {"visit": True, "visits": 2, "classified": "family"},
            ],
        )
        self.assertNotIn("last_departure", result["state_after_arrival_1"])
        self.assertEqual(result["state_after_departure_1"]["last_departure"], 1_000_100)
        self.assertNotIn("last_departure", result["state_after_flap"])
        self.assertEqual(result["state_after_arrival_2"]["visits"], 2)
        self.assertEqual(
            result["log_messages"],
            [
                f"visit#1 entity={ENTITY} mac=…00-01 class=family name=Alice",
                "notify -> Wi-Fi arrival http=200",
                "departure mac=…00-01",
                "departure mac=…00-01",
                f"visit#2 entity={ENTITY} mac=…00-01 class=family name=Alice",
                "notify -> Wi-Fi arrival http=200",
            ],
        )

    def test_arrival_departure_ordering_and_event_log_with_template_failure_fixture(
        self,
    ):
        baseline = self._run_arrival_departure_sequence(template_failure=None)
        for failure_kind in ("non_200", "invalid_json", "request_error"):
            with self.subTest(fixture=failure_kind):
                _clear_caches()
                result = self._run_arrival_departure_sequence(
                    template_failure=failure_kind
                )
                template_calls = [
                    c for c in result["http_calls"] if c[1].endswith("/api/template")
                ]
                states_calls = [
                    c for c in result["http_calls"] if c[1].endswith("/api/states")
                ]
                self.assertEqual(len(template_calls), 3)
                self.assertEqual(len(states_calls), 3)
                self.assertEqual(result["auth_reads"], 3)
                self.assertEqual(result["jwt_signs"], 3)
                self.assertEqual(result["save_counts"], baseline["save_counts"])
                self.assertEqual(result["events"], baseline["events"])
                self.assertEqual(result["outputs"], baseline["outputs"])
                self.assertEqual(result["log_messages"], baseline["log_messages"])
                self.assertEqual(
                    result["state_after_arrival_2"],
                    baseline["state_after_arrival_2"],
                )

    def test_unidentified_arrival_departure_review_and_event_log_ordering(self):
        with TemporaryDirectory() as directory:
            tmp = Path(directory)
            _write_auth(tmp)
            state_file = tmp / "tplink_visitor_state.json"
            log_file = tmp / "tplink_visitor_events.log"
            review_values = []
            now_ref = [2_000_000]

            def fake_request(method, url, headers=None, json=None, timeout=None):
                if url.endswith("/api/template"):
                    return SimpleNamespace(status_code=200, text="[]")
                if url.endswith("/api/services/input_text/set_value"):
                    review_values.append(json["value"])
                return SimpleNamespace(status_code=200, text="[]", json=lambda: [])

            with (
                patch.object(visitor, "CFG", str(tmp)),
                patch.object(visitor, "STATE_F", str(state_file)),
                patch.object(visitor, "LOG_F", str(log_file)),
                patch.object(visitor, "ha_ws", return_value=[DEFAULT_REGISTRY_ENTRY]),
                patch.object(
                    visitor.requests, "request", side_effect=fake_request, create=True
                ),
                patch.object(
                    visitor.jwt, "encode", return_value="signed-token", create=True
                ),
                patch.object(visitor.time, "time", side_effect=lambda: now_ref[0]),
                patch("sys.stdout", new_callable=io.StringIO),
            ):
                visitor.arrival("02:ab:cd:00:00:01", "GuestPhone")
                now_ref[0] += 60
                visitor.departure("02:ab:cd:00:00:01", "")
                now_ref[0] += visitor.NEW_VISIT_GAP
                _clear_caches()
                visitor.arrival("02:ab:cd:00:00:01", "GuestPhone")

            saved = json.loads(state_file.read_text())["devices"][MAC]
            self.assertEqual(saved["visits"], 2)
            self.assertEqual(saved["last_classified"], "none")
            self.assertEqual(saved["pending_since"], 2_000_060 + visitor.NEW_VISIT_GAP)
            self.assertEqual(review_values, ["clear", "GuestPhone (visit 2)"])
            self.assertEqual(
                _log_messages(log_file),
                [
                    f"visit#1 entity={ENTITY} mac=…00-01 class=none name=GuestPhone",
                    "notify -> New Wi-Fi device http=200",
                    "departure mac=…00-01",
                    f"visit#2 entity={ENTITY} mac=…00-01 class=none name=GuestPhone",
                    "notify -> Unidentified Wi-Fi device http=200",
                ],
            )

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
        template_json = json.dumps(DEFAULT_TEMPLATE_ITEMS)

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
                patch.object(visitor, "ha_ws", return_value=[DEFAULT_REGISTRY_ENTRY]),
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
