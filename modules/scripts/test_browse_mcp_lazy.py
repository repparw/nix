"""Regression checks for Browse MCP lazy startup and guidance filtering."""
import importlib.util
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


SCRIPT = Path(__file__).with_name("browse-mcp-lazy.py")
spec = importlib.util.spec_from_file_location("browse_mcp_lazy", SCRIPT)
browse = importlib.util.module_from_spec(spec)
spec.loader.exec_module(browse)


class GuidanceTest(unittest.TestCase):
    def test_unrelated_messages_pass_through(self):
        for line in [b'not json\n', b'{"method":"tools/call","params":{}}\n',
                     b'{"jsonrpc":"2.0","id":4,"result":{"content":[{"type":"text","text":"CAPTCHA appears on this page."}]}}\n',
                     b'{"jsonrpc":"2.0","id":5,"error":{"message":"Something failed"}}\n']:
            self.assertEqual(browse.rewrite_response(line), line)

    def test_stdio_round_trip(self):
        with tempfile.TemporaryDirectory() as directory:
            fake = Path(directory) / "browse"
            fake.write_text(f'#!{sys.executable}\n'
                'import json,sys\n'
                'assert sys.argv[1:] == ["mcp"]\n'
                f'instructions = {browse.GUIDANCE_REWRITES[0][0]!r}\n'
                'for line in sys.stdin:\n'
                '  msg = json.loads(line)\n'
                '  print(json.dumps({"jsonrpc":"2.0","id":msg["id"],"result":{"instructions":instructions}}),flush=True)\n')
            fake.chmod(0o755)
            completed = subprocess.run([sys.executable, str(SCRIPT), str(fake), "/missing-helium", str(Path(directory) / "profile")],
                input=b'{"jsonrpc":"2.0","id":1,"method":"initialize"}\n',
                capture_output=True, timeout=10)
            self.assertEqual(completed.returncode, 0, completed.stderr.decode())
            self.assertEqual(len(completed.stdout.splitlines()), 1)
            self.assertNotIn("Never solve", completed.stdout.decode())
            self.assertIn("handoff", completed.stdout.decode())


class EnsureBrowserTest(unittest.TestCase):
    def write_executable(self, path, body):
        path.write_text(f"#!{sys.executable}\n{body}")
        path.chmod(0o755)
        return path

    def run_ensure(self, directory, browse_script, helium_script, profile_dir):
        clock = [0.0]
        real_sleep = browse.time.sleep

        def fake_monotonic():
            return clock[0]

        def fake_sleep(seconds):
            clock[0] += seconds
            real_sleep(0.02)

        with (
            mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": directory}),
            mock.patch.object(browse.time, "monotonic", side_effect=fake_monotonic),
            mock.patch.object(browse.time, "sleep", side_effect=fake_sleep),
        ):
            browse.ensure_browser(str(browse_script), str(helium_script), str(profile_dir))

    def start_dummy_helium(self):
        return subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(30)", "helium"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )

    def test_starts_relay_when_helium_already_running(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            profile_dir = root / "browse-profile"
            profile_dir.mkdir()
            log = root / "events.log"
            probes = root / "probes.log"
            fake_browse = self.write_executable(
                root / "browse",
                f"""import json, pathlib, sys
log = pathlib.Path({str(log)!r})
probes = pathlib.Path({str(probes)!r})
events = log.read_text().splitlines() if log.exists() else []
if sys.argv[1:] == ["tabs"]:
    with log.open("a") as f:
        f.write("relay\\n")
    print(json.dumps({{"tabs": []}}))
elif sys.argv[1:] == ["status", "--json"]:
    if "relay" in events:
        with probes.open("a") as f:
            f.write("probe\\n")
        count = len(probes.read_text().splitlines())
        print(json.dumps({{"connected": count >= 2}}))
    else:
        print(json.dumps({{"relay": {{"running": False}}}}))
""",
            )
            fake_helium = self.write_executable(
                root / "helium",
                f"""import pathlib
with pathlib.Path({str(log)!r}).open("a") as f:
    f.write("helium\\n")
""",
            )
            dummy = self.start_dummy_helium()
            try:
                (profile_dir / "SingletonLock").symlink_to(f"{socket.gethostname()}-{dummy.pid}")
                self.run_ensure(directory, fake_browse, fake_helium, profile_dir)
            finally:
                dummy.terminate()
                dummy.wait(timeout=5)
            events = log.read_text().splitlines() if log.exists() else []
            self.assertEqual(events, ["relay"])

    def test_starts_relay_before_launching_helium(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            profile_dir = root / "browse-profile"
            profile_dir.mkdir()
            log = root / "events.log"
            fake_browse = self.write_executable(
                root / "browse",
                f"""import json, pathlib, sys
log = pathlib.Path({str(log)!r})
events = log.read_text().splitlines() if log.exists() else []
if sys.argv[1:] == ["tabs"]:
    with log.open("a") as f:
        f.write("relay\\n")
    print(json.dumps({{"tabs": []}}))
elif sys.argv[1:] == ["status", "--json"]:
    if "relay" in events and "helium" in events:
        print(json.dumps({{"connected": True}}))
    else:
        print(json.dumps({{"connected": False}}))
""",
            )
            fake_helium = self.write_executable(
                root / "helium",
                f"""import pathlib
with pathlib.Path({str(log)!r}).open("a") as f:
    f.write("helium\\n")
""",
            )

            self.run_ensure(directory, fake_browse, fake_helium, profile_dir)
            events = log.read_text().splitlines() if log.exists() else []
            self.assertEqual(events, ["relay", "helium"])

    def test_launches_browse_profile_when_only_other_profile_running(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            browse_profile = root / "browse-profile"
            work_profile = root / "ecoportal-profile"
            browse_profile.mkdir()
            work_profile.mkdir()
            log = root / "events.log"
            fake_browse = self.write_executable(
                root / "browse",
                f"""import json, pathlib, sys
log = pathlib.Path({str(log)!r})
events = log.read_text().splitlines() if log.exists() else []
if sys.argv[1:] == ["tabs"]:
    with log.open("a") as f:
        f.write("relay\\n")
    print(json.dumps({{"tabs": []}}))
elif sys.argv[1:] == ["status", "--json"]:
    print(json.dumps({{"connected": "relay" in events and "helium" in events}}))
""",
            )
            fake_helium = self.write_executable(
                root / "helium",
                f"""import pathlib
with pathlib.Path({str(log)!r}).open("a") as f:
    f.write("helium\\n")
""",
            )
            dummy = self.start_dummy_helium()
            try:
                (work_profile / "SingletonLock").symlink_to(f"{socket.gethostname()}-{dummy.pid}")
                self.run_ensure(directory, fake_browse, fake_helium, browse_profile)
            finally:
                dummy.terminate()
                dummy.wait(timeout=5)
            events = log.read_text().splitlines() if log.exists() else []
            self.assertEqual(events, ["relay", "helium"])

    def test_launches_browse_profile_on_stale_singleton_lock(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            browse_profile = root / "browse-profile"
            browse_profile.mkdir()
            # Current test runner is python without "helium" in cmdline.
            (browse_profile / "SingletonLock").symlink_to(f"{socket.gethostname()}-{os.getpid()}")
            self.assertFalse(browse.profile_running(browse_profile))
            # Non-existent PID should also be treated as stale.
            (browse_profile / "SingletonLock").unlink()
            (browse_profile / "SingletonLock").symlink_to(f"{socket.gethostname()}-99999999")
            self.assertFalse(browse.profile_running(browse_profile))


if __name__ == "__main__":
    unittest.main()
