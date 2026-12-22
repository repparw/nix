"""Unit tests for modules/scripts/helium-youtube.sh."""

import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPT_PATH = Path(sys.argv.pop(1)).resolve()
BASH = shutil.which("bash")
if not BASH:
    raise RuntimeError("bash not found in PATH")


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

        # Default stubs so tests only override what they care about.
        self.write_stub(
            "ndrop",
            f'printf "%s\\n" "$*" >> "{self.log_dir}/ndrop.log"\nexit 0\n',
        )
        self.write_stub(
            "helium",
            f'printf "%s\\n" "$*" >> "{self.log_dir}/helium.log"\nexit 0\n',
        )
        self.write_stub("curl", "exit 7\n")
        self.write_stub("websocat", "exit 1\n")

    def write_stub(self, name: str, body: str) -> Path:
        path = self.bin_dir / name
        path.write_text(f"#!{BASH}\n{body}")
        path.chmod(path.stat().st_mode | stat.S_IEXEC)
        return path

    def run_script(self, *args: str, extra_env: dict[str, str] | None = None):
        env = os.environ.copy()
        env["PATH"] = f"{self.bin_dir}:{env.get('PATH', '')}"
        env["HOME"] = str(self.root / "home")
        env["XDG_CONFIG_HOME"] = str(self.xdg_config)
        env["HELIUM_YOUTUBE_POLL_ATTEMPTS"] = "3"
        env["HELIUM_YOUTUBE_POLL_INTERVAL"] = "0.01"
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            ["bash", str(SCRIPT_PATH), *args],
            capture_output=True,
            text=True,
            env=env,
        )

    def read_log(self, name: str) -> str:
        path = self.log_dir / name
        return path.read_text() if path.exists() else ""

    def wait_for_log(self, name: str, timeout: float = 1.0) -> str:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            content = self.read_log(name)
            if content:
                return content
            time.sleep(0.01)
        return self.read_log(name)

    def test_setup_launches_extensions_page(self):
        result = self.run_script("--setup")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.read_log("helium.log").strip(),
            f"--user-data-dir={self.profile_dir} chrome://extensions",
        )

    def test_rejects_non_youtube_urls(self):
        for bad_url in [
            "https://example.com/watch?v=123",
            "https://music.youtube.com/watch?v=123",
            "https://evil-youtube.com/watch?v=123",
            "file:///etc/passwd",
            "not-a-url",
        ]:
            with self.subTest(url=bad_url):
                result = self.run_script(bad_url)
                self.assertEqual(result.returncode, 2)
                self.assertIn("refusing non-YouTube URL", result.stderr)

    def test_accepts_allowed_hosts_and_url_forms(self):
        (self.profile_dir / "DevToolsActivePort").write_text(
            "9222\n/devtools/browser\n"
        )
        targets = [
            {
                "type": "page",
                "url": "https://www.youtube.com/",
                "webSocketDebuggerUrl": "ws://127.0.0.1:9222/devtools/page/yt",
            }
        ]
        self.write_stub("curl", f"printf '%s\\n' '{json.dumps(targets)}'\n")
        self.write_stub(
            "websocat", 'cat >/dev/null\nprintf \'{"id":1,"result":{}}\\n\'\n'
        )

        for good_args in [
            ("https://youtube.com/watch?v=1",),
            ("https://www.youtube.com/watch?v=2",),
            ("http://m.youtube.com/watch?v=3",),
            ("https://youtu.be/abc123",),
            ("https://user:pass@WWW.YOUTUBE.COM:443/watch?v=4",),
            ("--app=https://youtu.be/apparg",),
        ]:
            with self.subTest(args=good_args):
                result = self.run_script(*good_args)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_custom_hosts_env_override(self):
        result = self.run_script(
            "https://invidious.example/watch?v=1",
            extra_env={"HELIUM_YOUTUBE_HOSTS": "invidious.example"},
        )
        self.assertEqual(
            result.returncode, 3
        )  # Accepted host, timed out waiting for CDP
        self.assertIn("timed out", result.stderr)

        rejected = self.run_script(
            "https://www.youtube.com/watch?v=1",
            extra_env={"HELIUM_YOUTUBE_HOSTS": "invidious.example"},
        )
        self.assertEqual(rejected.returncode, 2)

    def test_focuses_existing_window_when_no_url_given(self):
        (self.profile_dir / "DevToolsActivePort").write_text("9222\n")
        targets = [
            {
                "type": "page",
                "url": "https://www.youtube.com/",
                "webSocketDebuggerUrl": "ws://127.0.0.1:9222/devtools/page/yt",
            }
        ]
        self.write_stub("curl", f"printf '%s\\n' '{json.dumps(targets)}'\n")

        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.read_log("ndrop.log").strip(),
            "-F -c chrome-www.youtube.com__-Default true",
        )
        self.assertEqual(self.read_log("helium.log"), "")

    def test_prefers_youtube_page_target_and_navigates_in_place(self):
        (self.profile_dir / "DevToolsActivePort").write_text("9222\n")
        targets = [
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
        self.write_stub("curl", f"printf '%s\\n' '{json.dumps(targets)}'\n")
        self.write_stub(
            "websocat",
            f'printf "%s\\n" "$*" > "{self.log_dir}/websocat-args.log"\n'
            f'cat > "{self.log_dir}/websocat-payload.log"\n'
            'printf \'{"id":1,"result":{"frameId":"F1"}}\\n\'\n',
        )

        target_url = "https://www.youtube.com/watch?v=new123"
        result = self.run_script(target_url)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(
            "ws://127.0.0.1:9222/devtools/page/yt",
            self.read_log("websocat-args.log"),
        )
        payload = json.loads(self.read_log("websocat-payload.log"))
        self.assertEqual(payload["method"], "Page.navigate")
        self.assertEqual(payload["params"]["url"], target_url)
        self.assertIn("chrome-www.youtube.com__-Default", self.read_log("ndrop.log"))

    def test_falls_back_to_first_page_target(self):
        (self.profile_dir / "DevToolsActivePort").write_text("9222\n")
        targets = [
            {
                "type": "service_worker",
                "url": "https://www.youtube.com/sw.js",
                "webSocketDebuggerUrl": "ws://127.0.0.1:9222/devtools/page/sw",
            },
            {
                "type": "page",
                "url": "about:blank",
                "webSocketDebuggerUrl": "ws://127.0.0.1:9222/devtools/page/blank",
            },
        ]
        self.write_stub("curl", f"printf '%s\\n' '{json.dumps(targets)}'\n")
        self.write_stub(
            "websocat",
            f'printf "%s\\n" "$*" > "{self.log_dir}/websocat-args.log"\n'
            "cat >/dev/null\n"
            'printf \'{"id":1,"result":{}}\\n\'\n',
        )

        result = self.run_script("https://youtu.be/xyz")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(
            "ws://127.0.0.1:9222/devtools/page/blank",
            self.read_log("websocat-args.log"),
        )

    def test_existing_window_navigation_error_exits_3(self):
        (self.profile_dir / "DevToolsActivePort").write_text("9222\n")
        targets = [
            {
                "type": "page",
                "url": "https://www.youtube.com/",
                "webSocketDebuggerUrl": "ws://127.0.0.1:9222/devtools/page/yt",
            }
        ]
        self.write_stub("curl", f"printf '%s\\n' '{json.dumps(targets)}'\n")
        self.write_stub(
            "websocat",
            'cat >/dev/null\nprintf \'{"id":1,"result":{"errorText":"net::ERR_ABORTED"}}\\n\'\n',
        )

        result = self.run_script("https://www.youtube.com/watch?v=fail")
        self.assertEqual(result.returncode, 3)
        self.assertIn("navigation failed", result.stderr)

    def test_cold_launch_with_no_url_or_home_url_exits_immediately(self):
        stale = self.profile_dir / "DevToolsActivePort"
        stale.write_text("not-a-port\n")

        result = self.run_script("https://www.youtube.com")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(stale.exists())
        self.assertEqual(
            self.wait_for_log("helium.log").strip(),
            f"--user-data-dir={self.profile_dir} --app=https://www.youtube.com --remote-debugging-port=0",
        )

    def test_cold_launch_polls_and_navigates_watch_url(self):
        port_file = self.profile_dir / "DevToolsActivePort"
        targets = [
            {
                "type": "page",
                "url": "https://www.youtube.com/",
                "webSocketDebuggerUrl": "ws://127.0.0.1:9333/devtools/page/yt",
            }
        ]
        self.write_stub(
            "helium",
            f'printf "%s\\n" "$*" >> "{self.log_dir}/helium.log"\n'
            f'printf "9333\\n" > "{port_file}"\n',
        )
        self.write_stub(
            "curl",
            f'if [[ "$*" == *"127.0.0.1:9333/json/list"* ]]; then '
            f"printf '%s\\n' '{json.dumps(targets)}'; else exit 7; fi\n",
        )
        self.write_stub(
            "websocat",
            f'cat > "{self.log_dir}/websocat-payload.log"\n'
            'printf \'{"id":1,"result":{}}\\n\'\n',
        )

        result = self.run_script(
            "https://www.youtube.com/watch?v=cold1",
            extra_env={
                "HELIUM_YOUTUBE_POLL_ATTEMPTS": "100",
                "HELIUM_YOUTUBE_POLL_INTERVAL": "0.02",
            },
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        payload = json.loads(self.read_log("websocat-payload.log"))
        self.assertEqual(
            payload["params"]["url"], "https://www.youtube.com/watch?v=cold1"
        )
        self.assertIn("chrome-www.youtube.com__-Default", self.read_log("ndrop.log"))


if __name__ == "__main__":
    unittest.main()
