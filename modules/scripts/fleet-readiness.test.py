"""Run the readiness probe and deliverer against stubbed SSH and Discord."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

PROBE_SOURCE = Path(sys.argv.pop(1)).read_text()
DELIVER_SOURCE = Path(sys.argv.pop(1)).read_text()

WAITING_MOONSHINE = (
    "runtime_override=true\npersistent_override=false\ncandidate_root=true\n"
    "stream_active=true\nrunning_exe=/nix/store/candidate/bin/moonshine\n"
    "generated_exe=/nix/store/candidate-wrapper/bin/moonshine-server\n"
    "generated_binary=/nix/store/candidate/bin/moonshine\nservice_active=true\n"
)
READY_MOONSHINE = (
    "runtime_override=false\npersistent_override=false\ncandidate_root=false\n"
    "stream_active=false\nrunning_exe=/nix/store/upstream/bin/moonshine\n"
    "generated_exe=/nix/store/upstream-wrapper/bin/moonshine-server\n"
    "generated_binary=/nix/store/upstream/bin/moonshine\nservice_active=true\n"
)

SSH_STUB = """\
#!/bin/sh
if [ -f "$FIXTURE/ssh-fail" ]; then
  echo "ssh: connection refused" >&2
  exit 255
fi
cat "$FIXTURE/ssh-response"
"""

DISCORD_STUB = """\
#!/bin/sh
printf '%s\\n' "$*" >> "$FIXTURE/discord-calls"
if [ -f "$FIXTURE/discord-fails" ]; then
  exit 1
fi
echo "fixture-message-id"
"""


class Readiness(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.fix = self.root / "fixture"
        self.fix.mkdir()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        for name, text in [("ssh", SSH_STUB), ("discord-notify", DISCORD_STUB)]:
            stub = self.bin / name
            stub.write_text(text)
            stub.chmod(0o755)
        self.env = os.environ | {
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "FIXTURE": str(self.fix),
        }

    def write_script(self, source, token_value):
        script = self.root / "script"
        script.write_text(source.replace("@FLEET_ALPHA_ADDRESS@", token_value))
        return script

    def run_probe(self, state, watcher=None, response=None, fail=False):
        (self.fix / "ssh-fail").unlink(missing_ok=True)
        (self.fix / "ssh-response").write_text(response or "")
        if fail:
            (self.fix / "ssh-fail").write_text("1")
        arguments = [str(self.probe), "--state", str(state)]
        if watcher is not None:
            arguments += ["--watcher", watcher]
        return subprocess.run(
            ["bash", *arguments], env=self.env, text=True, capture_output=True
        )

    def run_deliver(self, state):
        script = self.root / "deliver"
        script.write_text(
            DELIVER_SOURCE.replace("@FLEET_ALPHA_ADDRESS@", "alpha-fixture")
        )
        return subprocess.run(
            ["bash", str(script)],
            env=self.env | {"FLEET_UPDATE_STATE": str(state)},
            text=True,
            capture_output=True,
        )

    def events(self, state):
        events = [
            json.loads(p.read_text())
            for p in (state / "readiness-events").glob("*.json")
        ]
        return sorted(events, key=lambda event: event["timestamp_us"])

    def last(self, state, watcher):
        return json.loads((state / "readiness" / f"last-{watcher}.json").read_text())

    def setUpProbe(self):
        self.probe = self.write_script(PROBE_SOURCE, "alpha-fixture")

    def test_usage_and_unknown_watcher_fail_closed(self):
        self.setUpProbe()
        state = self.root / "state"
        self.assertNotEqual(self.run_probe(state, watcher="nope").returncode, 0)
        self.assertNotEqual(
            self.run_probe(
                state, watcher="moonshine-pr227-runtime; invalid"
            ).returncode,
            0,
        )

    def test_moonshine_ready_requires_running_generated_binary(self):
        self.setUpProbe()
        broken = [
            READY_MOONSHINE.replace("service_active=true", "service_active=false"),
            READY_MOONSHINE.replace("running_exe=/nix/store/upstream", "running_exe="),
            READY_MOONSHINE.replace(
                "generated_binary=/nix/store/upstream",
                "generated_binary=/nix/store/other",
            ),
            READY_MOONSHINE.replace(
                "generated_binary=/nix/store/upstream/bin/moonshine\n", ""
            ),
        ]
        for i, response in enumerate(broken):
            state = self.root / f"moonshine-bad-{i}"
            result = self.run_probe(
                state, watcher="moonshine-pr227-runtime", response=response
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(self.events(state)[0]["status"], "waiting")

    def test_moonshine_ready_is_config_match_not_test_build_absence(self):
        self.setUpProbe()
        state = self.root / "moonshine-config-match"
        self.run_probe(
            state,
            watcher="moonshine-pr227-runtime",
            response=READY_MOONSHINE.replace(
                "/nix/store/upstream/bin/moonshine",
                "/nix/store/test-build/bin/moonshine",
            ),
        )
        event = self.events(state)[0]
        self.assertEqual(event["status"], "ready")
        self.assertIn("runtime matches its generated unit", event["message"])

    def test_unavailable_keeps_previous_status_and_resumes(self):
        self.setUpProbe()
        state = self.root / "state"
        self.run_probe(
            state, watcher="moonshine-pr227-runtime", response=WAITING_MOONSHINE
        )
        self.assertEqual(len(self.events(state)), 1)

        result = self.run_probe(state, watcher="moonshine-pr227-runtime", fail=True)
        self.assertEqual(
            result.returncode, 0, "an unreachable Alpha must never fail the caller"
        )
        self.assertIn("unavailable", result.stderr)
        self.assertEqual(len(self.events(state)), 1)
        self.assertEqual(
            self.last(state, "moonshine-pr227-runtime")["status"], "waiting"
        )

        self.run_probe(
            state, watcher="moonshine-pr227-runtime", response=READY_MOONSHINE
        )
        events = self.events(state)
        self.assertEqual(
            len(events), 2, "resume after failure reports the pending transition"
        )
        self.assertEqual(events[1]["status"], "ready")

    def test_crash_after_enqueue_does_not_duplicate(self):
        self.setUpProbe()
        state = self.root / "state"
        self.run_probe(
            state, watcher="moonshine-pr227-runtime", response=WAITING_MOONSHINE
        )
        self.assertEqual(len(self.events(state)), 1)
        (state / "readiness" / "last-moonshine-pr227-runtime.json").unlink()
        self.run_probe(
            state, watcher="moonshine-pr227-runtime", response=WAITING_MOONSHINE
        )
        events = self.events(state)
        self.assertEqual(len(events), 1, "replayed transition must not enqueue twice")
        self.assertEqual(
            self.last(state, "moonshine-pr227-runtime")["status"], "waiting"
        )

    def test_moonshine_reports_override_evidence_then_clear(self):
        self.setUpProbe()
        state = self.root / "state"
        self.run_probe(
            state, watcher="moonshine-pr227-runtime", response=WAITING_MOONSHINE
        )
        events = self.events(state)
        self.assertEqual(events[0]["status"], "waiting")
        self.assertIn("runtime=true", events[0]["message"])
        self.assertIn("stream_active=true", events[0]["message"])
        self.assertEqual(
            events[0]["evidence"]["running_exe"], "/nix/store/candidate/bin/moonshine"
        )

        self.run_probe(
            state, watcher="moonshine-pr227-runtime", response=READY_MOONSHINE
        )
        events = self.events(state)
        self.assertEqual(events[1]["status"], "ready")
        self.assertIn("runtime matches its generated unit", events[1]["message"])

    def test_events_carry_complete_protocol(self):
        self.setUpProbe()
        state = self.root / "state"
        self.run_probe(
            state, watcher="moonshine-pr227-runtime", response=READY_MOONSHINE
        )
        event = self.events(state)[0]
        self.assertEqual(event["schema_version"], 1)
        self.assertEqual(event["kind"], "readiness")
        self.assertRegex(event["event_id"], r"^[0-9a-f]{64}$")
        self.assertIsInstance(event["timestamp_us"], int)
        self.assertIn("matches its generated unit", event["detail"])

    def test_deliverer_posts_once_and_acks(self):
        self.setUpProbe()
        state = self.root / "state"
        self.run_probe(
            state, watcher="moonshine-pr227-runtime", response=READY_MOONSHINE
        )
        entries = sorted((state / "readiness-events").glob("*.json"))
        self.assertEqual(len(entries), 1)

        result = self.run_deliver(state)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(list((state / "readiness-events").glob("*.json"))), 0)
        calls = (self.fix / "discord-calls").read_text().splitlines()
        self.assertEqual(len(calls), 1)
        self.assertIn("post", calls[0])
        self.assertIn("ready", calls[0])

        self.run_probe(
            state, watcher="moonshine-pr227-runtime", response=WAITING_MOONSHINE
        )
        (self.fix / "discord-calls").unlink(missing_ok=True)
        (self.fix / "discord-fails").write_text("1")
        result = self.run_deliver(state)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            len(list((state / "readiness-events").glob("*.json"))),
            1,
            "a failed post must leave the exact bytes queued",
        )

        (self.fix / "discord-fails").unlink()
        (self.fix / "discord-calls").unlink(missing_ok=True)
        self.run_deliver(state)
        self.assertEqual(len(list((state / "readiness-events").glob("*.json"))), 0)
        self.assertEqual(
            len((self.fix / "discord-calls").read_text().splitlines()),
            1,
            "the retried post must happen exactly once",
        )

    def test_three_undelivered_transitions_remain_distinct_and_ordered(self):
        self.setUpProbe()
        state = self.root / "cycle"
        for response in (WAITING_MOONSHINE, READY_MOONSHINE, WAITING_MOONSHINE):
            result = self.run_probe(
                state, watcher="moonshine-pr227-runtime", response=response
            )
            self.assertEqual(result.returncode, 0, result.stderr)
        events = self.events(state)
        self.assertEqual(
            [event["status"] for event in events], ["waiting", "ready", "waiting"]
        )
        self.assertEqual(len({event["event_id"] for event in events}), 3)
        result = self.run_deliver(state)
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = (self.fix / "discord-calls").read_text().splitlines()
        self.assertEqual(len(calls), 3)
        self.assertIn("waiting", calls[0])
        self.assertIn("ready", calls[1])
        self.assertIn("waiting", calls[2])
        self.assertEqual(list((state / "readiness-events").glob("*.json")), [])

    def test_deliverer_skips_malformed_entries_without_posting(self):
        state = self.root / "state"
        (state / "readiness-events").mkdir(parents=True)
        (state / "readiness-events" / "broken.json").write_text("{not json")
        (state / "readiness-events" / "wrong.json").write_text(
            json.dumps({"schema_version": 2, "kind": "readiness"})
        )
        result = self.run_deliver(state)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(list((state / "readiness-events").glob("*.json"))), 2)
        self.assertFalse((self.fix / "discord-calls").exists())

    def test_deliverer_discards_retired_events(self):
        self.setUpProbe()
        state = self.root / "state"
        self.run_probe(state, response=READY_MOONSHINE)
        outbox = state / "readiness-events"
        for status in ("waiting", "ready"):
            entry = outbox / f"retired-{status}.json"
            event = self.events(state)[0] | {
                "watcher": "sonarr-jellyfin",
                "status": status,
            }
            entry.write_text(json.dumps(event))
            if status == "ready":
                entry.with_suffix(".json.posted").touch()
        self.assertEqual(self.run_deliver(state).returncode, 0)
        self.assertEqual(list(outbox.glob("*.json*")), [])
        calls = (self.fix / "discord-calls").read_text().splitlines()
        self.assertEqual(len(calls), 1)
        self.assertIn("moonshine-pr227-runtime", calls[0])


if __name__ == "__main__":
    unittest.main()
