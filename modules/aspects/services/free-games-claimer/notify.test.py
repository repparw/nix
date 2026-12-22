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

    def run_notify(
        self, fail=False, service_result="success", notify_state=None, as_root=False
    ):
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
        cmd = ["bash", str(ROOT / "notify.sh")]
        if as_root and os.geteuid() != 0:
            unshare = shutil.which("unshare")
            if unshare is None:
                self.skipTest("unshare is required to test EUID=0 privilege drop")
            probe = subprocess.run(
                [unshare, "-r", "true"],
                text=True,
                capture_output=True,
            )
            if probe.returncode != 0:
                self.skipTest(f"user namespaces unavailable: {probe.stderr.strip()}")
            cmd = [unshare, "-r", *cmd]
        return subprocess.run(
            cmd,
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

    def test_epic_login_and_captcha_hints_require_vnc_opt_in(self):
        (self.state / "logs" / "epic-games.status").write_text("1\n")
        (self.state / "logs" / "epic-games.log").write_text(
            "Not signed in anymore\nCAPTCHA challenge\n"
        )
        self.assertEqual(self.run_notify(service_result="exit-code").returncode, 0)
        msg = self.messages()[0]
        self.assertIn("epic-games needs login: rerun with FGC_ENABLE_VNC=1,", msg)
        self.assertIn(
            "epic-games encountered a captcha: rerun with FGC_ENABLE_VNC=1,", msg
        )
        self.assertNotIn("SHOW=1", msg)

    def test_gog_expired_session_and_captcha_hints_include_show(self):
        (self.state / "logs" / "gog.status").write_text("1\n")
        (self.state / "logs" / "gog.log").write_text(
            "GOG: saved session expired; headed login required.\nCAPTCHA challenge\n"
        )
        self.assertEqual(self.run_notify(service_result="exit-code").returncode, 0)
        msg = self.messages()[0]
        self.assertIn("gog needs login: rerun with FGC_ENABLE_VNC=1 and SHOW=1,", msg)
        self.assertIn(
            "gog encountered a captcha: rerun with FGC_ENABLE_VNC=1 and SHOW=1,", msg
        )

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
            json.dumps(
                {
                    "me": {
                        "old-game": {"title": "Old Game", "status": "claimed"},
                        "new-game": {"title": "New Game", "status": "claimed"},
                    }
                }
            )
        )
        legacy = self.state / "notify-state.json"
        legacy.write_text(json.dumps({"gog|me|old-game": "claimed"}))
        legacy.chmod(0o600)
        # Simulate fgc being unable to read the root-owned 0600 legacy file
        # while still allowing fgc-owned reads through setpriv.
        fake_setpriv = self.bin / "setpriv"
        fake_setpriv.write_text(
            f"#!{shutil.which('bash')}\n"
            'while [ "$#" -gt 0 ]; do\n'
            '  if [ "$1" = "--" ]; then shift; break; fi\n'
            "  shift\n"
            "done\n"
            'for arg in "$@"; do\n'
            '  case "$arg" in\n'
            "    *notify-state.json*)\n"
            '      echo "cat: notify-state.json: Permission denied" >&2\n'
            "      exit 1\n"
            "      ;;\n"
            "  esac\n"
            "done\n"
            'exec "$@"\n'
        )
        fake_setpriv.chmod(0o755)
        failed = self.run_notify(fail=True, notify_state=notify_state, as_root=True)
        self.assertNotEqual(failed.returncode, 0)
        self.assertFalse((notify_state / "notify-state.json").exists())
        self.assertEqual(json.loads(legacy.read_text()), {"gog|me|old-game": "claimed"})

        result = self.run_notify(notify_state=notify_state, as_root=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        msgs = self.messages()
        self.assertEqual(len(msgs), 1)
        self.assertIn("✅ gog: New Game", msgs[0])
        self.assertNotIn("Old Game", msgs[0])
        self.assertEqual(
            json.loads((notify_state / "notify-state.json").read_text()),
            {"gog|me|old-game": "claimed", "gog|me|new-game": "claimed"},
        )

        # Subsequent runs use the new state directory without re-importing legacy.
        legacy.write_text("not-json\n")
        second = self.run_notify(notify_state=notify_state, as_root=True)
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertEqual(msgs, self.messages())

    def test_symlinked_legacy_notify_state_is_ignored(self):
        notify_state = Path(self.tmp.name) / "notify-state"
        notify_state.mkdir()
        canary = Path(self.tmp.name) / "canary-state.json"
        canary.write_text(json.dumps({"gog|me|game": "claimed"}))
        (self.state / "notify-state.json").symlink_to(canary)
        (self.state / "data" / "gog.json").write_text(
            json.dumps({"me": {"game": {"title": "Game", "status": "claimed"}}})
        )
        result = self.run_notify(notify_state=notify_state)
        self.assertEqual(result.returncode, 0, result.stderr)
        msgs = self.messages()
        self.assertEqual(len(msgs), 1)
        self.assertIn("✅ gog: Game", msgs[0])

    def test_fifo_legacy_notify_state_is_ignored(self):
        notify_state = Path(self.tmp.name) / "notify-state"
        notify_state.mkdir()
        os.mkfifo(self.state / "notify-state.json")
        result = self.run_notify(notify_state=notify_state)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.messages(), [])

    def test_invalid_legacy_notify_state_fails_visibly_and_preserves_file(self):
        notify_state = Path(self.tmp.name) / "notify-state"
        notify_state.mkdir()
        legacy = self.state / "notify-state.json"
        legacy.write_text("{corrupt\n")
        legacy.chmod(0o600)
        (self.state / "data" / "gog.json").write_text(
            json.dumps({"me": {"game": {"title": "Game", "status": "claimed"}}})
        )
        result = self.run_notify(notify_state=notify_state)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Invalid legacy notify-state.json", result.stderr)
        self.assertEqual(self.messages(), [])
        self.assertFalse((notify_state / "notify-state.json").exists())
        self.assertEqual(legacy.read_text(), "{corrupt\n")

    def test_privilege_drop_failure_fails_visibly_and_preserves_state(self):
        notify_state = Path(self.tmp.name) / "notify-state"
        notify_state.mkdir()
        state_file = notify_state / "notify-state.json"
        state_file.write_text(json.dumps({"gog|me|game": "claimed"}))
        # Even a failing id binary in PATH must not bypass the built-in EUID check.
        broken_id = self.bin / "id"
        broken_id.write_text(f"#!{shutil.which('bash')}\nexit 1\n")
        broken_id.chmod(0o755)
        fake_setpriv = self.bin / "setpriv"
        fake_setpriv.write_text(
            f"#!{shutil.which('bash')}\n"
            'echo "setpriv: failed to drop privileges" >&2\n'
            "exit 1\n"
        )
        fake_setpriv.chmod(0o755)
        result = self.run_notify(notify_state=notify_state, as_root=True)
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


if __name__ == "__main__":
    unittest.main()
