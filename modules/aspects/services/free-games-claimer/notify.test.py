"""Exercise notification batching, replay, and generic service failures."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent


class NotifyTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.state = Path(self.tmp.name) / "state"
        (self.state / "data").mkdir(parents=True)
        (self.state / "logs").mkdir()
        self.bin = Path(self.tmp.name) / "bin"
        self.bin.mkdir()
        fake = self.bin / "discord-notify"
        fake.write_text(
            f"#!{shutil.which('bash')}\n"
            'if [ "${NOTIFY_FAIL:-0}" = 1 ]; then exit 1; fi\n'
            'printf "%s\\0" "$2" >> "$NOTIFY_OUTPUT"\n'
        )
        fake.chmod(0o755)
        self.log = Path(self.tmp.name) / "messages"
        for store in ("epic-games", "gog"):
            (self.state / "logs" / f"{store}.status").write_text("0\n")
            (self.state / "logs" / f"{store}.log").write_text("ok\n")

    def run_notify(self, fail=False, service_result="success", notify_state=None):
        env = os.environ.copy()
        env.update(
            {
                "PATH": str(self.bin) + os.pathsep + env["PATH"],
                "FGC_STATE_DIR": str(self.state),
                "FGC_CLAIM_DIFF": str(ROOT / "claim-diff.jq"),
                "NOTIFY_OUTPUT": str(self.log),
                "NOTIFY_FAIL": "1" if fail else "0",
                "SERVICE_RESULT": service_result,
            }
        )
        if notify_state is not None:
            env["FGC_NOTIFY_STATE_DIR"] = str(notify_state)
        else:
            env.pop("FGC_NOTIFY_STATE_DIR", None)
        return subprocess.run(
            ["bash", str(ROOT / "notify.sh")],
            env=env,
            text=True,
            capture_output=True,
        )

    def messages(self):
        return (
            [chunk.decode() for chunk in self.log.read_bytes().split(b"\0") if chunk]
            if self.log.exists()
            else []
        )

    def test_many_claims_are_batched_without_losing_state(self):
        games = {
            f"game-{i}": {
                "title": f"Game {i}",
                "url": "https://example.com/game",
                "status": "claimed",
            }
            for i in range(75)
        }
        (self.state / "data" / "epic-games.json").write_text(json.dumps({"me": games}))
        result = self.run_notify()
        self.assertEqual(result.returncode, 0, result.stderr)
        msgs = self.messages()
        self.assertGreater(len(msgs), 1)
        self.assertTrue(all(len(m) < 2000 for m in msgs))
        self.assertEqual(sum(m.count("✅ epic:") for m in msgs), 75)
        self.assertEqual(
            len(json.loads((self.state / "notify-state.json").read_text())), 75
        )
        second = self.run_notify()
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertEqual(msgs, self.messages())

    def test_failed_delivery_is_replayed(self):
        (self.state / "data" / "gog.json").write_text(
            json.dumps({"me": {"game": {"title": "Game", "status": "claimed"}}})
        )
        self.assertNotEqual(self.run_notify(fail=True).returncode, 0)
        self.assertFalse((self.state / "notify-state.json").exists())
        self.assertEqual(self.run_notify().returncode, 0)
        self.assertEqual(len(self.messages()), 1)
        self.assertIn("✅ gog: Game", self.messages()[0])

    def test_store_failure_is_reported_without_json_change(self):
        (self.state / "logs" / "gog.status").write_text("1\n")
        self.assertEqual(self.run_notify(service_result="exit-code").returncode, 0)
        self.assertIn("Store gog run failed", self.messages()[0])
        self.assertIn("exit-code", self.messages()[0])

    def test_symlinked_status_file_is_ignored(self):
        canary = Path(self.tmp.name) / "canary.txt"
        canary.write_text("CANARY_SECRET_MARKER\n")
        canary.chmod(0o400)
        status_path = self.state / "logs" / "epic-games.status"
        status_path.unlink()
        status_path.symlink_to(canary)
        result = self.run_notify()
        self.assertEqual(result.returncode, 0, result.stderr)
        msgs = self.messages()
        self.assertEqual(len(msgs), 1)
        self.assertNotIn("CANARY_SECRET_MARKER", msgs[0])
        self.assertIn("Store epic-games run failed", msgs[0])

    def test_symlinked_json_database_is_ignored(self):
        canary = Path(self.tmp.name) / "canary.json"
        canary.write_text(
            json.dumps(
                {
                    "me": {
                        "secret": {
                            "title": "CANARY_SECRET_MARKER",
                            "status": "claimed",
                        }
                    }
                }
            )
        )
        (self.state / "data" / "epic-games.json").symlink_to(canary)
        result = self.run_notify()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.messages(), [])

    def test_symlinked_log_file_is_ignored(self):
        canary = Path(self.tmp.name) / "canary.log"
        canary.write_text("Not signed in anymore\ncaptcha\n")
        (self.state / "logs" / "epic-games.status").write_text("1\n")
        log_path = self.state / "logs" / "epic-games.log"
        log_path.unlink()
        log_path.symlink_to(canary)
        result = self.run_notify()
        self.assertEqual(result.returncode, 0, result.stderr)
        msgs = self.messages()
        self.assertEqual(len(msgs), 1)
        self.assertNotIn("needs login", msgs[0])
        self.assertNotIn("captcha", msgs[0])

    def test_non_numeric_status_is_replaced_with_invalid(self):
        (self.state / "logs" / "epic-games.status").write_text("CANARY_SECRET_MARKER\n")
        result = self.run_notify()
        self.assertEqual(result.returncode, 0, result.stderr)
        msgs = self.messages()
        self.assertEqual(len(msgs), 1)
        self.assertNotIn("CANARY_SECRET_MARKER", msgs[0])
        self.assertIn("(status invalid)", msgs[0])

    def test_pending_status_is_preserved(self):
        (self.state / "logs" / "epic-games.status").write_text("pending\n")
        result = self.run_notify()
        self.assertEqual(result.returncode, 0, result.stderr)
        msgs = self.messages()
        self.assertEqual(len(msgs), 1)
        self.assertIn("(status pending)", msgs[0])

    def test_notify_state_dir_and_legacy_migration(self):
        notify_state = Path(self.tmp.name) / "notify-state"
        notify_state.mkdir()
        (self.state / "data" / "gog.json").write_text(
            json.dumps({"me": {"game": {"title": "Game", "status": "claimed"}}})
        )
        (self.state / "notify-state.json").write_text(
            json.dumps({"gog|me|game": "claimed"})
        )
        result = self.run_notify(notify_state=notify_state)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.messages(), [])
        self.assertEqual(
            json.loads((notify_state / "notify-state.json").read_text()),
            {"gog|me|game": "claimed"},
        )

    def test_privilege_drop_failure_fails_visibly_and_preserves_state(self):
        notify_state = Path(self.tmp.name) / "notify-state"
        notify_state.mkdir()
        state_file = notify_state / "notify-state.json"
        state_file.write_text(json.dumps({"gog|me|game": "claimed"}))
        fake_id = self.bin / "id"
        fake_id.write_text(f"#!{shutil.which('bash')}\necho 0\n")
        fake_id.chmod(0o755)
        fake_setpriv = self.bin / "setpriv"
        fake_setpriv.write_text(
            f"#!{shutil.which('bash')}\n"
            'echo "setpriv: failed to drop privileges" >&2\n'
            "exit 1\n"
        )
        fake_setpriv.chmod(0o755)
        result = self.run_notify(notify_state=notify_state)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("setpriv: failed to drop privileges", result.stderr)
        self.assertEqual(self.messages(), [])
        self.assertEqual(json.loads(state_file.read_text()), {"gog|me|game": "claimed"})

    def test_unreadable_file_fails_visibly_and_preserves_state(self):
        if os.geteuid() == 0:
            self.skipTest("root bypasses chmod 000 read restriction")
        notify_state = Path(self.tmp.name) / "notify-state"
        notify_state.mkdir()
        state_file = notify_state / "notify-state.json"
        state_file.write_text(json.dumps({"gog|me|game": "claimed"}))
        status_path = self.state / "logs" / "epic-games.status"
        status_path.chmod(0o000)
        self.addCleanup(status_path.chmod, 0o644)
        result = self.run_notify(notify_state=notify_state)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(result.stderr.strip())
        self.assertEqual(self.messages(), [])
        self.assertEqual(json.loads(state_file.read_text()), {"gog|me|game": "claimed"})

    def test_login_and_captcha_hints_reference_opt_in_vnc(self):
        (self.state / "logs" / "epic-games.status").write_text("1\n")
        (self.state / "logs" / "epic-games.log").write_text(
            "Not signed in anymore\ncaptcha\n"
        )
        result = self.run_notify()
        self.assertEqual(result.returncode, 0, result.stderr)
        msgs = self.messages()
        self.assertEqual(len(msgs), 1)
        self.assertIn("FGC_ENABLE_VNC=1", msgs[0])
        self.assertIn("vnc.passwd", msgs[0])
        self.assertIn("docs/services/free-games-claimer.md", msgs[0])


if __name__ == "__main__":
    unittest.main()
