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
REGISTRY_ENTRY = {
    "platform": "lan_presence",
    "unique_id": "02:ab:cd:00:00:01",
    "entity_id": ENTITY,
    "name": None,
    "labels": [],
}
STATES_PAYLOAD = [
    {"entity_id": "sensor.temp", "attributes": {"friendly_name": "Temp"}},
    {
        "entity_id": "person.alice",
        "attributes": {"friendly_name": "Alice", "device_trackers": [ENTITY]},
    },
]
TEMPLATE_FAILURES = {
    "non_200": lambda: SimpleNamespace(status_code=500, text="error"),
    "invalid_json": lambda: SimpleNamespace(status_code=200, text="{bad"),
    "malformed_payload": lambda: SimpleNamespace(
        status_code=200, text=json.dumps({"entity_id": "person.alice"})
    ),
    "bad_trackers": lambda: SimpleNamespace(
        status_code=200,
        text=json.dumps(
            [{"entity_id": "person.alice", "device_trackers": "not-a-list"}]
        ),
    ),
    "request_error": lambda: (_ for _ in ()).throw(TimeoutError("timeout")),
}


def _clear_caches():
    for fn in (visitor.tracker_registry, visitor.person_map, visitor.ha_token):
        fn.cache_clear()


def _write_auth(cfg_dir: Path):
    storage = cfg_dir / ".storage"
    storage.mkdir(exist_ok=True)
    (storage / "auth").write_text(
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


class VisitorTest(unittest.TestCase):
    def setUp(self):
        _clear_caches()
        self.addCleanup(_clear_caches)

    def test_reply_uses_live_registry_and_keeps_existing_visit_count(self):
        entry = REGISTRY_ENTRY.copy()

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

    def test_person_map_uses_template_and_caches(self):
        payload = json.dumps(
            [
                {"entity_id": "sensor.x", "device_trackers": ["device_tracker.x"]},
                {
                    "entity_id": "person.alice",
                    "friendly_name": "Alice",
                    "device_trackers": [ENTITY],
                },
                {
                    "entity_id": "person.bob",
                    "friendly_name": "",
                    "device_trackers": ["device_tracker.bob"],
                },
            ]
        )
        with patch.object(
            visitor,
            "ha_request",
            return_value=SimpleNamespace(status_code=200, text=payload),
        ) as req:
            expected = {ENTITY: "Alice", "device_tracker.bob": "bob"}
            self.assertEqual(visitor.person_map(), expected)
            self.assertEqual(visitor.person_map(), expected)
            req.assert_called_once_with(
                "POST", "/api/template", {"template": visitor.PERSON_TEMPLATE}
            )

    def test_person_map_falls_back_to_states_on_template_failure(self):
        for kind, fail in TEMPLATE_FAILURES.items():
            with self.subTest(failure=kind):
                visitor.person_map.cache_clear()
                urls = []

                def fake_request(method, url, payload=None):
                    urls.append((method, url))
                    if url == "/api/template":
                        return fail()
                    return SimpleNamespace(status_code=200, json=lambda: STATES_PAYLOAD)

                with patch.object(visitor, "ha_request", side_effect=fake_request):
                    self.assertEqual(visitor.person_map(), {ENTITY: "Alice"})
                self.assertEqual(
                    urls, [("POST", "/api/template"), ("GET", "/api/states")]
                )

    def test_person_map_logs_once_when_both_endpoints_fail(self):
        with (
            patch.object(
                visitor,
                "ha_request",
                return_value=SimpleNamespace(status_code=503, text="down"),
            ),
            patch.object(visitor, "log") as mock_log,
        ):
            self.assertEqual(visitor.person_map(), {})
            mock_log.assert_called_once_with("person lookup failed: RuntimeError")

    def test_ha_token_is_cached(self):
        with TemporaryDirectory() as directory:
            _write_auth(Path(directory))
            with (
                patch.object(visitor, "CFG", directory),
                patch.object(
                    visitor.jwt, "encode", return_value="tok", create=True
                ) as enc,
            ):
                self.assertEqual(visitor.ha_token(), "tok")
                self.assertEqual(visitor.ha_token(), "tok")
                enc.assert_called_once()

    def test_arrival_coalesces_save_before_notify_and_caches_requests(self):
        with TemporaryDirectory() as directory:
            cfg = Path(directory)
            _write_auth(cfg)
            state, log_file = cfg / "state.json", cfg / "events.log"
            events, calls = [], []
            orig_save = visitor.save

            def tracked_save(path, data):
                events.append("save")
                return orig_save(path, data)

            def fake_request(method, url, headers=None, json=None, timeout=None):
                calls.append((method, url))
                if url.endswith("/api/template"):
                    body = '[{"entity_id":"person.alice","friendly_name":"Alice","device_trackers":["device_tracker.lan_device"]}]'
                    return SimpleNamespace(status_code=200, text=body)
                if "/api/services/notify/" in url:
                    events.append("notify")
                    self.assertTrue(state.exists())
                return SimpleNamespace(status_code=200, text="[]", json=lambda: [])

            stdout = io.StringIO()
            with (
                patch.object(visitor, "CFG", str(cfg)),
                patch.object(visitor, "STATE_F", str(state)),
                patch.object(visitor, "LOG_F", str(log_file)),
                patch.object(visitor, "save", side_effect=tracked_save),
                patch.object(visitor, "ha_ws", return_value=[REGISTRY_ENTRY.copy()]),
                patch.object(
                    visitor.jwt, "encode", return_value="tok", create=True
                ) as enc,
                patch.object(
                    visitor.requests, "request", side_effect=fake_request, create=True
                ),
                patch.object(sys, "stdout", stdout),
            ):
                visitor.arrival(MAC, "Phone")

            self.assertEqual(
                json.loads(stdout.getvalue()),
                {"visit": True, "visits": 1, "classified": "family"},
            )
            self.assertEqual(events, ["save", "notify"])
            enc.assert_called_once()
            self.assertEqual(sum(u.endswith("/api/template") for _, u in calls), 1)
            self.assertEqual(sum(u.endswith("/api/states") for _, u in calls), 0)

    def test_classify_and_mark_visitor_save_once(self):
        with TemporaryDirectory() as directory:
            state = Path(directory) / "state.json"
            state.write_text(
                json.dumps({"devices": {MAC: {"name": "Phone", "visits": 2}}})
            )
            orig_save = visitor.save
            with (
                patch.object(visitor, "STATE_F", str(state)),
                patch.object(visitor, "ha_ws", return_value=[REGISTRY_ENTRY.copy()]),
                patch.object(visitor, "person_map", return_value={}),
                patch.object(visitor, "set_state"),
                patch.object(visitor, "clear_prompt"),
                patch.object(visitor, "save", side_effect=orig_save) as spy_save,
            ):
                visitor.classify("name", MAC, "Guest")
                self.assertEqual(spy_save.call_count, 1)
                spy_save.reset_mock()
                visitor.mark_visitor(MAC)
                self.assertEqual(spy_save.call_count, 1)

    def test_log_appends_without_rewrite_and_compacts_over_limit(self):
        with TemporaryDirectory() as directory:
            log_file = Path(directory) / "events.log"
            with (
                patch.object(visitor, "LOG_F", str(log_file)),
                patch.object(visitor, "MAX_LOG", 4),
                patch.object(visitor, "MAX_LOG_BYTES", 150),
            ):
                visitor.log("msg-0")
                inode = log_file.stat().st_ino
                visitor.log("msg-1")
                self.assertEqual(log_file.stat().st_ino, inode)
                for i in range(2, 10):
                    visitor.log(f"msg-{i}")
                lines = log_file.read_text().splitlines()
                self.assertEqual(len(lines), 4)
                self.assertEqual(
                    [line.split(" ", 2)[2] for line in lines],
                    ["msg-6", "msg-7", "msg-8", "msg-9"],
                )

    def test_arrival_departure_ordering_with_template_fallback(self):
        with TemporaryDirectory() as directory:
            cfg = Path(directory)
            state, log_file = cfg / "state.json", cfg / "events.log"
            now = [1_700_000_000]

            def fake_request(method, url, payload=None):
                if url == "/api/template":
                    return TEMPLATE_FAILURES["non_200"]()
                if url == "/api/states":
                    return SimpleNamespace(status_code=200, json=lambda: STATES_PAYLOAD)
                return SimpleNamespace(status_code=200, text="[]", json=lambda: [])

            with (
                patch.object(visitor, "STATE_F", str(state)),
                patch.object(visitor, "LOG_F", str(log_file)),
                patch.object(visitor, "ha_ws", return_value=[REGISTRY_ENTRY.copy()]),
                patch.object(visitor, "ha_request", side_effect=fake_request),
                patch.object(visitor.time, "time", side_effect=lambda: now[0]),
                patch.object(sys, "stdout", io.StringIO()),
            ):
                visitor.arrival(MAC, "Phone")
                now[0] += 60
                visitor.departure(MAC, "Phone")
                now[0] += 60  # short flap (< NEW_VISIT_GAP)
                visitor.arrival(MAC, "Phone")
                now[0] += 60
                visitor.departure(MAC, "Phone")
                now[0] += visitor.NEW_VISIT_GAP + 10
                visitor.arrival(MAC, "Phone")

            self.assertEqual(json.loads(state.read_text())["devices"][MAC]["visits"], 2)
            msgs = [l.split(" ", 2)[2] for l in log_file.read_text().splitlines()]
            self.assertEqual(
                [m.split(" ")[0] for m in msgs],
                ["visit#1", "notify", "departure", "departure", "visit#2", "notify"],
            )
