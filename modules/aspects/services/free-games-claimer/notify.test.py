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
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.state = self.root / "state"
        self.db = self.state / "data/gog.json"
        self.status = self.state / "logs/gog.status"
        self.log = self.status.with_name("gog.log")
        self.legacy = self.state / "notify-state.json"
        self.history = self.root / "notify/notify-state.json"
        for path in (self.db, self.status, self.history):
            path.parent.mkdir(parents=True)
        self.status.write_text("0\n")
        self.stub(
            "discord-notify",
            '[[ "$1" == post && ! -e offline ]]\nprintf "%s\\0" "$2" >> messages',
        )
        self.stub(
            "setpriv",
            """
            [[ "$1 $2 $3 $4 $5" == "--reuid=fgc --regid=fgc --clear-groups --no-new-privs --" ]]
            shift 5
            [[ "$*" != *notify-state.json* ]]
            exec "$@"
        """,
        )

    def stub(self, name, body):
        script = self.root / name
        script.write_text(f"#!{shutil.which('bash')}\nset -eu\n{body}\n")
        script.chmod(0o755)

    def claims(self, *titles):
        games = {t: {"title": t, "status": "claimed"} for t in titles}
        self.db.write_text(json.dumps({"me": games}))

    def notify(self, *, failure=False, service="success"):
        result = subprocess.run(
            ["bash", ROOT / "notify.sh"],
            cwd=self.root,
            env={
                "PATH": f"{self.root}:{os.environ['PATH']}",
                "FGC_STATE_DIR": self.state,
                "FGC_NOTIFY_STATE_DIR": self.history.parent,
                "FGC_CLAIM_DIFF": ROOT / "claim-diff.jq",
                "SERVICE_RESULT": service,
            },
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertEqual(result.returncode != 0, failure, result.stderr)
        messages = self.root / "messages"
        if failure:
            self.assertFalse(messages.exists())
            return result.stderr
        return messages.read_text() if messages.exists() else ""

    def test_batch_and_deduplicate(self):
        self.claims(*(f"Game {i}" for i in range(75)))
        sent = self.notify()
        messages = sent.rstrip("\0").split("\0")
        self.assertGreater(len(messages), 1)
        self.assertTrue(all(len(m) < 2000 for m in messages))
        self.assertEqual(sent.count("✅ gog:"), 75)
        self.assertEqual(len(json.loads(self.history.read_text())), 75)
        self.assertEqual(self.notify(), sent)

    def test_retry_migrates_history_only_after_delivery(self):
        self.claims("Old", "New")
        old = {"gog|me|Old": "claimed"}
        self.legacy.write_text(json.dumps(old))
        self.legacy.chmod(0o600)
        (self.root / "offline").touch()
        self.notify(failure=True)
        self.assertFalse(self.history.exists())
        self.assertEqual(json.loads(self.legacy.read_text()), old)
        (self.root / "offline").unlink()
        sent = self.notify()
        self.assertIn("✅ gog: New", sent)
        self.assertNotIn("Old", sent)
        self.assertEqual(
            json.loads(self.history.read_text()), old | {"gog|me|New": "claimed"}
        )
        self.legacy.write_text("invalid")
        self.assertEqual(self.notify(), sent)

    def test_recovery(self):
        self.status.write_text("1\n")
        self.log.write_text(
            "GOG: saved session expired; headed login required.\nCAPTCHA"
        )
        sent = self.notify(service="exit-code")
        self.assertIn("Store gog run failed", sent)
        self.assertIn("exit-code", sent)
        for reason in ("needs login", "encountered a captcha"):
            self.assertIn(f"gog {reason}: rerun with FGC_ENABLE_VNC=1 and SHOW=1", sent)

    def test_status(self):
        for value, expected in [("pending", "pending"), ("private", "invalid")]:
            self.status.write_text(value + "\n")
            sent = self.notify()
            self.assertIn(f"(status {expected})", sent)
            self.assertNotIn("private", sent)

    def test_ignore_linked_inputs(self):
        self.claims("Private")
        self.log.write_text("Not signed in anymore. captcha")
        for path in (self.status, self.db, self.log):
            path.symlink_to(path.rename(path.with_suffix(".target")))
        sent = self.notify()
        self.assertIn("(status not started)", sent)
        self.assertEqual(sent.count("\n"), 1)

    def test_ignore_linked_or_special_legacy_history(self):
        self.claims("New")
        target = self.root / "old"
        target.write_text('{"gog|me|New":"claimed"}')
        for create in (
            self.legacy.symlink_to,
            self.legacy.hardlink_to,
            lambda _: os.mkfifo(self.legacy),
        ):
            create(target)
            self.assertIn("✅ gog: New", self.notify())
            self.legacy.unlink()
            self.history.unlink()
            (self.root / "messages").unlink()

    def test_invalid_history_preserved(self):
        self.claims("New")
        for invalid in ("{corrupt", '{"key":42}'):
            self.legacy.write_text(invalid)
            self.assertIn("Invalid notify-state.json", self.notify(failure=True))
            self.assertFalse(self.history.exists())
            self.assertEqual(self.legacy.read_text(), invalid)

    def test_failed_reads_preserve_history(self):
        self.history.write_text("{}")
        self.claims("New")
        if os.geteuid() != 0:
            self.status.chmod(0)
            self.assertIn("Permission denied", self.notify(failure=True))
            self.status.chmod(0o600)
        self.stub("setpriv", "echo 'drop failed' >&2; exit 1")
        self.assertIn("drop failed", self.notify(failure=True))
        self.assertEqual(self.history.read_text(), "{}")


if __name__ == "__main__":
    unittest.main()
