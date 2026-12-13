"""Regression checks for Browse MCP lazy startup and status annotation."""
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


def request_line(method, params=None, request_id=1):
    message = {"jsonrpc": "2.0", "id": request_id, "method": method}
    if params is not None:
        message["params"] = params
    return (json.dumps(message) + "\n").encode()


def call_line(name, arguments=None, request_id=1):
    params = {"name": name}
    if arguments is not None:
        params["arguments"] = arguments
    return request_line("tools/call", params, request_id)


class NeedsBrowserTest(unittest.TestCase):
    def test_read_only_calls_never_wake(self):
        for line in [
            request_line("initialize", {}),
            request_line("tools/list", {}),
            request_line("ping"),
            request_line("notifications/initialized"),
            call_line("status", {}),
            call_line("status"),
            b"not json\n",
            b'{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{}}\n',
            b'{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":7}}\n',
        ]:
            self.assertFalse(browse.needs_browser(line), line)

    def test_browser_actions_wake(self):
        for line in [
            call_line("execute", {"code": "return 1"}),
            call_line("navigate", {"url": "https://example.org"}),
            call_line("snapshot", {}),
            call_line("tabs", {"action": "list"}),
            call_line("tabs", {"action": "new", "url": "https://example.org"}),
            call_line("tabs", {"action": "close", "tab": 1}),
            call_line("tabs", {}),
            call_line("tabs"),
            call_line("handoff", {"message": "sign in"}),
            call_line("settings", {}),
        ]:
            self.assertTrue(browse.needs_browser(line), line)


class AnnotateStatusTest(unittest.TestCase):
    def annotate(self, result, is_status=True):
        response = {"jsonrpc": "2.0", "id": 1, "result": result}
        return browse.annotate_status_response((json.dumps(response) + "\n").encode(), is_status)

    def paired_offline_payload(self):
        return {
            "connected": False,
            "pairingState": "paired-offline",
            "nextStep": "The paired browser is reconnecting; try again in a few seconds.",
            "extension": {
                "connected": False,
                "pairingState": "paired-offline",
                "nextStep": "The paired browser is reconnecting; try again in a few seconds.",
            },
            "tabs": [],
        }

    def test_paired_offline_status_is_annotated(self):
        payload = self.paired_offline_payload()
        result = {
            "structuredContent": payload,
            "content": [{"type": "text", "text": json.dumps(payload, separators=(",", ":"))}],
        }
        annotated = json.loads(self.annotate(result))["result"]
        for candidate in (annotated["structuredContent"], json.loads(annotated["content"][0]["text"])):
            self.assertTrue(candidate["nextStep"].startswith("The paired browser is reconnecting"))
            self.assertIn("Helium is asleep", candidate["nextStep"])
            self.assertIn("autoLaunch is available", candidate["nextStep"])
            self.assertIn("Helium is asleep", candidate["extension"]["nextStep"])
            self.assertIn("autoLaunch", candidate)
        self.assertEqual(annotated["structuredContent"]["pairingState"], "paired-offline")

    def test_annotation_is_idempotent(self):
        payload = self.paired_offline_payload()
        once = self.annotate({"structuredContent": payload})
        twice = browse.annotate_status_response(once, True)
        self.assertEqual(once, twice)

    def test_connected_and_unpaired_status_pass_through(self):
        for payload in [
            {"connected": True, "pairingState": "paired", "nextStep": None},
            {"connected": False, "pairingState": "unpaired", "nextStep": "Pair the browser."},
            {"connected": False, "nextStep": "No pairing state."},
        ]:
            line = self.annotate({"structuredContent": payload})
            self.assertEqual(json.loads(line)["result"]["structuredContent"], payload)
            self.assertNotIn(b"Helium is asleep", line)

    def test_non_status_and_malformed_pass_through(self):
        payload = self.paired_offline_payload()
        result = {"structuredContent": payload, "content": [{"type": "text", "text": "CAPTCHA appears on this page."}]}
        line = self.annotate(result, is_status=False)
        self.assertNotIn(b"Helium is asleep", line)
        for raw in [b"not json\n", b'{"method":"tools/call","params":{}}\n',
                    b'{"jsonrpc":"2.0","id":5,"error":{"message":"Something failed"}}\n']:
            self.assertEqual(browse.annotate_status_response(raw, True), raw)


class StdioTest(unittest.TestCase):
    def test_status_preflight_does_not_launch_helium_and_captcha_guidance_passes_through(self):
        instructions = ("For a captcha or interactive challenge, try solving it first on the "
                        "user's behalf, and hand it off if it doesn't clear.")
        payload = {
            "connected": False,
            "pairingState": "paired-offline",
            "nextStep": "The paired browser is reconnecting; try again in a few seconds.",
            "tabs": [],
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            marker = root / "helium-launched"
            fake = root / "browse"
            fake.write_text(f'#!{sys.executable}\n'
                'import json,sys\n'
                'assert sys.argv[1:] == ["mcp"]\n'
                f'instructions = {instructions!r}\n'
                f'payload = {payload!r}\n'
                'for line in sys.stdin:\n'
                '  msg = json.loads(line)\n'
                '  if msg.get("method") == "initialize":\n'
                '    result = {"instructions": instructions, "serverInfo": {"name": "browse", "version": "0.3.1"}}\n'
                '  elif msg.get("params", {}).get("name") == "status":\n'
                '    result = {"structuredContent": payload, "content": [{"type": "text", "text": json.dumps(payload)}]}\n'
                '  else:\n'
                '    result = {}\n'
                '  print(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": result}), flush=True)\n')
            fake.chmod(0o755)
            fake_helium = root / "helium"
            fake_helium.write_text(f"#!{sys.executable}\n"
                f"import pathlib\npathlib.Path({str(marker)!r}).write_text('launched')\n")
            fake_helium.chmod(0o755)
            completed = subprocess.run([sys.executable, str(SCRIPT), str(fake), str(fake_helium), str(root / "profile")],
                input=b'{"jsonrpc":"2.0","id":1,"method":"initialize"}\n'
                      b'{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"status","arguments":{}}}\n',
                capture_output=True, timeout=10)
            self.assertEqual(completed.returncode, 0, completed.stderr.decode())
            self.assertFalse(marker.exists())
            lines = completed.stdout.decode().splitlines()
            self.assertEqual(len(lines), 2)
            init = json.loads(lines[0])["result"]
            self.assertEqual(init["instructions"], instructions)
            status = json.loads(lines[1])["result"]["structuredContent"]
            self.assertIn("Helium is asleep", status["nextStep"])
            self.assertIn("autoLaunch", status)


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
