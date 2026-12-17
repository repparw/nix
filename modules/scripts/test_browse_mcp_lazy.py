"""Regression checks for Browse MCP lazy startup."""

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
    def test_non_tool_calls_never_wake(self):
        for line in [
            request_line("initialize", {}),
            request_line("tools/list", {}),
            request_line("ping"),
            request_line("notifications/initialized"),
            b"not json\n",
            b'{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{}}\n',
            b'{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":7}}\n',
        ]:
            self.assertFalse(browse.needs_browser(line), line)

    def test_tool_calls_wake(self):
        for line in [
            call_line("status", {}),
            call_line("status"),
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


class StdioTest(unittest.TestCase):
    def test_initialize_passes_through_without_launching_helium(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            marker = root / "helium-launched"
            fake = root / "browse"
            fake.write_text(
                f"#!{sys.executable}\n"
                "import json, sys\n"
                'assert sys.argv[1:] == ["mcp"]\n'
                "for line in sys.stdin:\n"
                "    msg = json.loads(line)\n"
                '    if msg.get("method") == "initialize":\n'
                '        result = {"serverInfo": {"name": "browse", "version": "0.3.1"}}\n'
                "    else:\n"
                '        result = {"tools": []}\n'
                '    print(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": result}), flush=True)\n'
            )
            fake.chmod(0o755)
            fake_helium = root / "helium"
            fake_helium.write_text(
                f"#!{sys.executable}\n"
                f"import pathlib\npathlib.Path({str(marker)!r}).write_text('launched')\n"
            )
            fake_helium.chmod(0o755)
            completed = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPT),
                    str(fake),
                    str(fake_helium),
                    str(root / "profile"),
                    "/missing-systemd-run",
                ],
                input=request_line("initialize", {}, 1)
                + request_line("tools/list", {}, 2),
                capture_output=True,
                timeout=10,
            )
            self.assertEqual(completed.returncode, 0, completed.stderr.decode())
            self.assertFalse(marker.exists())
            responses = [
                json.loads(line) for line in completed.stdout.decode().splitlines()
            ]
            self.assertEqual(len(responses), 2)
            self.assertEqual(
                responses[0]["result"]["serverInfo"],
                {"name": "browse", "version": "0.3.1"},
            )

    @unittest.skipUnless(os.environ.get("BROWSE_BIN"), "BROWSE_BIN not set")
    def test_real_browse_binary_handshake(self):
        browse_bin = os.environ["BROWSE_BIN"]
        expected_version = os.environ.get("BROWSE_VERSION")
        with tempfile.TemporaryDirectory() as directory:
            env = {**os.environ, "HOME": directory}
            completed = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPT),
                    browse_bin,
                    "/missing-helium",
                    f"{directory}/.config/net.imput.helium",
                    "/missing-systemd-run",
                ],
                input=(
                    request_line(
                        "initialize",
                        {
                            "protocolVersion": "2025-03-26",
                            "capabilities": {},
                            "clientInfo": {"name": "opencode", "version": "1"},
                        },
                        1,
                    )
                    + request_line("tools/list", {}, 2)
                ),
                capture_output=True,
                env=env,
                timeout=15,
            )
            self.assertEqual(completed.returncode, 0, completed.stderr.decode())
            by_id = {
                msg["id"]: msg["result"]
                for line in completed.stdout.decode().splitlines()
                if (msg := json.loads(line)).get("id") is not None
            }
            self.assertEqual(by_id[1]["serverInfo"]["name"], "browse")
            if expected_version:
                self.assertEqual(by_id[1]["serverInfo"]["version"], expected_version)
            tools = {tool["name"] for tool in by_id[2]["tools"]}
            self.assertIn("navigate", tools)
            self.assertIn("snapshot", tools)
            self.assertNotIn("execute", tools)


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
            mock.patch.dict(
                os.environ, {"XDG_RUNTIME_DIR": directory, "DISPLAY": ":1"}
            ),
            mock.patch.object(browse.time, "monotonic", side_effect=fake_monotonic),
            mock.patch.object(browse.time, "sleep", side_effect=fake_sleep),
        ):
            browse.ensure_browser(
                str(browse_script),
                str(helium_script),
                str(profile_dir),
                "/missing-systemd-run",
            )

    def test_filtered_mcp_environment_launches_in_desktop_session(self):
        with (
            mock.patch.dict(os.environ, {"HOME": "/home/test"}, clear=True),
            mock.patch.object(browse.subprocess, "run") as run,
            mock.patch.object(browse.subprocess, "Popen") as popen,
        ):
            browse.launch_helium("/helium", "/systemd-run")
            popen.assert_not_called()
            run.assert_called_once()
            args = run.call_args.args[0]
            self.assertEqual(args[0], "/systemd-run")
            self.assertIn("--user", args)
            self.assertEqual(args[-1], "/helium")
            self.assertEqual(
                run.call_args.kwargs["env"]["XDG_RUNTIME_DIR"],
                f"/run/user/{os.getuid()}",
            )

    def test_wayland_environment_launches_directly(self):
        with (
            mock.patch.dict(os.environ, {"WAYLAND_DISPLAY": "wayland-2"}, clear=True),
            mock.patch.object(browse.subprocess, "run") as run,
            mock.patch.object(browse.subprocess, "Popen") as popen,
        ):
            browse.launch_helium("/helium", "/systemd-run")
            run.assert_not_called()
            self.assertEqual(popen.call_args.args[0], ["/helium"])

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
                (profile_dir / "SingletonLock").symlink_to(
                    f"{socket.gethostname()}-{dummy.pid}"
                )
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
                (work_profile / "SingletonLock").symlink_to(
                    f"{socket.gethostname()}-{dummy.pid}"
                )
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
            (browse_profile / "SingletonLock").symlink_to(
                f"{socket.gethostname()}-{os.getpid()}"
            )
            self.assertFalse(browse.profile_running(browse_profile))
            # Non-existent PID should also be treated as stale.
            (browse_profile / "SingletonLock").unlink()
            (browse_profile / "SingletonLock").symlink_to(
                f"{socket.gethostname()}-99999999"
            )
            self.assertFalse(browse.profile_running(browse_profile))


if __name__ == "__main__":
    unittest.main()
