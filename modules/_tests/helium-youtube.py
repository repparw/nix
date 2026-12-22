"""Unit tests for modules/scripts/helium-youtube.sh."""

import json
import os
from pathlib import Path
import shutil
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPT_PATH = Path(sys.argv.pop(1)).resolve()
BASH = shutil.which("bash") or ""
ALLOWED_HOSTS = os.environ.get("HELIUM_YOUTUBE_HOSTS", "").split()
if not BASH:
    raise RuntimeError("bash not found in PATH")
if not ALLOWED_HOSTS:
    raise RuntimeError("HELIUM_YOUTUBE_HOSTS must be supplied by Nix")


class HeliumYouTubeTests(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmpdir.cleanup)
        self.root = Path(self.tmpdir.name)
        self.bin_dir = self.root / "bin"
        self.bin_dir.mkdir()
        self.xdg_config = self.root / "config"
        self.profile_dir = self.xdg_config / "helium-youtube"
        self.profile_dir.mkdir(parents=True)
        self.log_dir = self.root / "logs"
        self.log_dir.mkdir()
        self.write_stub("ndrop", f'printf "%s\\n" "$*" >> "{self.log_dir}/ndrop.log"')
        self.write_stub("helium", f'printf "%s\\n" "$*" >> "{self.log_dir}/helium.log"')
        self.write_stub("curl", "exit 7")
        self.write_stub("websocat", "exit 1")

    def write_stub(self, name: str, body: str) -> None:
        path = self.bin_dir / name
        path.write_text(f"#!{BASH}\n{body}\n")
        path.chmod(path.stat().st_mode | stat.S_IEXEC)

    def setup_cdp(
        self,
        *,
        port: int = 9222,
        targets: list[dict] | None = None,
        reply: str = '{"id":1,"result":{}}',
        cold: bool = False,
    ) -> None:
        targets = targets or [
            {
                "type": "page",
                "url": "https://www.youtube.com/",
                "webSocketDebuggerUrl": f"ws://127.0.0.1:{port}/devtools/page/yt",
            }
        ]
        port_file = self.profile_dir / "DevToolsActivePort"
        (self.log_dir / "websocat-payload.log").unlink(missing_ok=True)
        if cold:
            port_file.unlink(missing_ok=True)
            self.write_stub(
                "helium",
                f'printf "%s\\n" "$*" >> "{self.log_dir}/helium.log"\n'
                f'printf "{port}\\n" > "{port_file}"',
            )
            self.write_stub(
                "curl",
                f'[[ "$*" == *"127.0.0.1:{port}/json/list"* ]] && '
                f"printf '%s\\n' '{json.dumps(targets)}' || exit 7",
            )
        else:
            port_file.write_text(f"{port}\n/devtools/browser\n")
            self.write_stub("curl", f"printf '%s\\n' '{json.dumps(targets)}'")
        self.write_stub(
            "websocat",
            f'printf "%s\\n" "$*" > "{self.log_dir}/websocat-args.log"\n'
            f'cat > "{self.log_dir}/websocat-payload.log"\n'
            f"printf '%s\\n' '{reply}'",
        )

    def write_history(self, rows: list[tuple[str, int]]) -> None:
        path = self.profile_dir / "Default" / "History"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.unlink(missing_ok=True)
        with sqlite3.connect(path) as conn:
            conn.execute("CREATE TABLE urls (url TEXT, last_visit_time INTEGER)")
            conn.executemany("INSERT INTO urls VALUES (?, ?)", rows)

    def run_script(self, *args: str, poll_attempts: int = 100):
        env = {
            **os.environ,
            "PATH": f"{self.bin_dir}:{os.environ.get('PATH', '')}",
            "HOME": str(self.root / "home"),
            "XDG_CONFIG_HOME": str(self.xdg_config),
            "HELIUM_YOUTUBE_POLL_ATTEMPTS": str(poll_attempts),
            "HELIUM_YOUTUBE_POLL_INTERVAL": "0.02",
        }
        return subprocess.run(
            ["bash", str(SCRIPT_PATH), *args], capture_output=True, text=True, env=env
        )

    def read_log(self, name: str) -> str:
        path = self.log_dir / name
        return path.read_text() if path.exists() else ""

    def wait_for_log(self, name: str, timeout: float = 1.0) -> str:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if content := self.read_log(name):
                return content
            time.sleep(0.01)
        return self.read_log(name)

    def test_setup_and_host_allowlist(self):
        self.assertEqual(self.run_script("--setup").returncode, 0)
        self.assertEqual(
            self.read_log("helium.log").strip(),
            f"--user-data-dir={self.profile_dir} chrome://extensions",
        )
        for bad in (
            "https://example.com/watch?v=1",
            "https://music.youtube.com/watch?v=1",
            "not-a-url",
        ):
            self.assertEqual(self.run_script(bad).returncode, 2, bad)

        self.setup_cdp()
        good = [
            *(f"https://{h}/watch?v=1" for h in ALLOWED_HOSTS),
            f"https://u:p@{ALLOWED_HOSTS[0].upper()}:443/watch?v=2",
            f"--app=https://{ALLOWED_HOSTS[-1]}/abc",
        ]
        for arg in good:
            res = self.run_script(arg)
            self.assertEqual(res.returncode, 0, f"{arg}: {res.stderr}")

    def test_reuses_existing_window(self):
        self.setup_cdp(
            targets=[
                {
                    "type": "background_page",
                    "url": "chrome-extension://abc/bg.html",
                    "webSocketDebuggerUrl": "ws://127.0.0.1:9222/devtools/page/bg",
                },
                {
                    "type": "page",
                    "url": "about:blank",
                    "webSocketDebuggerUrl": "ws://127.0.0.1:9222/devtools/page/blank",
                },
                {
                    "type": "page",
                    "url": "https://www.youtube.com/watch?v=old",
                    "webSocketDebuggerUrl": "ws://127.0.0.1:9222/devtools/page/yt",
                },
            ]
        )
        self.assertEqual(self.run_script().returncode, 0)
        self.assertEqual(
            self.read_log("ndrop.log").strip(),
            "-F -c chrome-www.youtube.com__-Default true",
        )
        self.assertEqual(self.read_log("helium.log"), "")
        self.assertEqual(self.read_log("websocat-payload.log"), "")

        self.assertEqual(
            self.run_script("https://www.youtube.com/watch?v=new123").returncode, 0
        )
        self.assertIn("devtools/page/yt", self.read_log("websocat-args.log"))
        self.assertEqual(
            json.loads(self.read_log("websocat-payload.log"))["params"]["url"],
            "https://www.youtube.com/watch?v=new123",
        )

        self.setup_cdp(reply='{"id":1,"result":{"errorText":"net::ERR_ABORTED"}}')
        self.assertEqual(
            self.run_script("https://www.youtube.com/watch?v=fail").returncode, 3
        )

    def test_cold_start_no_args_without_history(self):
        stale = self.profile_dir / "DevToolsActivePort"
        stale.write_text("not-a-port\n")

        res = self.run_script(poll_attempts=2)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertFalse(stale.exists())
        self.assertEqual(
            self.wait_for_log("helium.log").strip(),
            f"--user-data-dir={self.profile_dir} --app=https://www.youtube.com --remote-debugging-port=0",
        )
        self.assertEqual(self.read_log("websocat-payload.log"), "")

        for home in ("https://www.youtube.com", "https://www.youtube.com/"):
            self.assertEqual(self.run_script(home, poll_attempts=2).returncode, 0, home)

    def test_cold_start_no_args_resumes_history(self):
        for stored, expected in (
            (
                "https://www.youtube.com/watch?v=resumed&t=123s",
                "https://www.youtube.com/watch?v=resumed",
            ),
            (
                "https://www.youtube.com/watch?t=45&v=abc",
                "https://www.youtube.com/watch?v=abc",
            ),
            (
                "https://www.youtube.com/watch?t=45#frag",
                "https://www.youtube.com/watch#frag",
            ),
        ):
            with self.subTest(stored=stored):
                self.setup_cdp(port=9333, cold=True)
                self.write_history(
                    [
                        ("https://www.youtube.com/watch?v=older", 50),
                        (stored, 100),
                        ("https://www.youtube.com/signin?next=/", 200),
                        ("https://www.youtube.com/logout", 250),
                        ("https://example.com/other", 300),
                    ]
                )
                res = self.run_script()
                self.assertEqual(res.returncode, 0, res.stderr)
                self.assertEqual(
                    json.loads(self.read_log("websocat-payload.log"))["params"]["url"],
                    expected,
                )

        (self.profile_dir / "DevToolsActivePort").unlink(missing_ok=True)
        self.write_stub("curl", "exit 7")
        self.write_history([("https://www.youtube.com/", 400)])
        self.assertEqual(self.run_script(poll_attempts=2).returncode, 0)

    def test_cold_start_explicit_url_precedence_and_timeout(self):
        self.setup_cdp(port=9333, cold=True)
        self.write_history([("https://www.youtube.com/watch?v=from-history", 100)])

        res = self.run_script("https://www.youtube.com/watch?v=explicit")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(
            json.loads(self.read_log("websocat-payload.log"))["params"]["url"],
            "https://www.youtube.com/watch?v=explicit",
        )

        (self.profile_dir / "DevToolsActivePort").unlink(missing_ok=True)
        self.write_stub("curl", "exit 7")
        self.assertEqual(
            self.run_script(
                "https://www.youtube.com/watch?v=timeout", poll_attempts=2
            ).returncode,
            3,
        )


if __name__ == "__main__":
    unittest.main()
