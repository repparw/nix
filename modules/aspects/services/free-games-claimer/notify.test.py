import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

from notify import changes


class NotifyTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.db = self.root / "data/gog.json"
        self.status = self.root / "logs/gog.status"
        self.log = self.status.with_name("gog.log")
        self.history = self.root / "notify/notify-state.json"
        for path in (self.db, self.status, self.history):
            path.parent.mkdir()
        self.db.write_text("{}")
        self.status.write_text("current 0\n")
        stub = self.root / "discord-notify"
        stub.write_text(
            f"#!{shutil.which('bash')}\nset -eu\n"
            '[[ "$1" == post && ! -e offline ]]\nprintf "%s\\0" "$2" >> messages\n'
        )
        stub.chmod(0o755)

    def notify(self, *, failure=False, service="success"):
        result = subprocess.run(
            [sys.executable, "-I", Path(__file__).with_name("notify.py")],
            cwd=self.root,
            env={
                "PATH": f"{self.root}:{os.environ['PATH']}",
                "FGC_STATE_DIR": self.root,
                "FGC_NOTIFY_STATE_DIR": self.history.parent,
                "MONITOR_SERVICE_RESULT": service,
                "MONITOR_INVOCATION_ID": "current",
                "MONITOR_EXIT_STATUS": "0" if service == "success" else "75",
            },
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertEqual(result.returncode != 0, failure, result.stderr)
        messages = self.root / "messages"
        if not messages.exists():
            return ""
        sent = messages.read_text()
        messages.unlink()
        return sent

    def test_error_and_recovery_once(self):
        game = {"status": "Unauthorized", "url": "https://gog.com/game"}
        db = {
            "me": {"Game": game, "old": {"status": "existed"}, "bad": {"status": []}},
            "invalid": 5,
        }
        lines, state = changes(db, {})
        self.assertEqual(lines, ["⚠️ gog: Game (Unauthorized) — https://gog.com/game"])
        self.assertEqual(state, {"gog|me|Game": "Unauthorized"})
        self.assertEqual(changes(db, state), ([], state))
        game["status"] = "claimed"
        self.assertEqual(changes(db, state)[0], ["✅ gog: Game — https://gog.com/game"])

    def test_batch_and_retry_only_after_delivery(self):
        games = {f"Game {i}": {"status": "claimed"} for i in range(75)}
        games["Game 0"]["padding"] = "x" * 150000
        self.db.write_text(json.dumps({"me": games}))
        old = '{"gog|me|Game 0":"claimed"}'
        self.history.write_text(old)
        offline = self.root / "offline"
        offline.touch()
        self.assertEqual(self.notify(failure=True), "")
        self.assertEqual(self.history.read_text(), old)
        offline.unlink()
        sent = self.notify()
        messages = sent.rstrip("\0").split("\0")
        self.assertGreater(len(messages), 1)
        self.assertTrue(all(len(m) < 2000 for m in messages))
        self.assertEqual(sent.count("✅ gog:"), 74)
        self.assertNotIn("Game 0", sent)
        self.assertEqual(len(json.loads(self.history.read_text())), 75)
        self.assertEqual(self.notify(), "")

    def test_truncated_database_does_not_hide_recovery(self):
        self.status.write_text("current 75\n")
        self.db.write_text("{")
        with self.log.open("wb") as log:
            log.seek(1 << 30)
            log.write(b"headed login required.\nCAPTCHA")
        sent = self.notify(service="exit-code", failure=True)
        self.assertIn("Store gog run failed (status 75)", sent)
        self.assertIn("exit-code (exit 75)", sent)
        for reason in ("needs login", "encountered a captcha"):
            self.assertIn(f"gog {reason}: rerun with FGC_ENABLE_VNC=1 and SHOW=1", sent)
        self.assertFalse(self.history.exists())

    def test_stale_or_invalid_status(self):
        self.log.write_text("captcha")
        for value in ("previous 1", "current private", "current " + "7" * 100):
            self.status.write_text(value)
            sent = self.notify(service="exit-code")
            self.assertIn("invalid GOG status", sent)
            self.assertNotIn("captcha", sent)
            self.assertNotIn("private", sent)

    def test_untrusted_inputs(self):
        target = self.root / "private"
        target.write_text('{"user":{"Private":{"status":"claimed"}}}')
        self.db.unlink()
        self.db.symlink_to(target)
        self.assertNotIn("Private", self.notify(failure=True))
        self.db.unlink()
        os.mkfifo(self.db)
        self.notify(failure=True)
        self.db.unlink()
        with self.db.open("wb") as db:
            db.truncate(1 << 30)
        self.notify(failure=True)
        self.assertFalse(self.history.exists())

    def test_invalid_history_preserved(self):
        for invalid in ("", "{corrupt", '{"key":42}'):
            self.history.write_text(invalid)
            self.assertIn("history preserved", self.notify(failure=True))
            self.assertEqual(self.history.read_text(), invalid)
        self.history.unlink()
        self.history.symlink_to(self.db)
        self.notify(failure=True)
        self.assertTrue(self.history.is_symlink())


if __name__ == "__main__":
    unittest.main()
