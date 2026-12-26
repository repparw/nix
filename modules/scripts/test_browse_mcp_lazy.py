"""Regression checks for Browse MCP lazy startup."""

import contextlib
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
        for params in (
            {"name": "status"},
            {"name": "tabs", "arguments": {"action": "list"}},
        ):
            self.assertTrue(browse.needs_browser(request_line("tools/call", params)))


class StdioTest(unittest.TestCase):
    def test_discovery_passes_through_without_launching_helium(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            marker = root / "helium-launched"
            fake = root / "browse"
            fake.write_text(
                f"#!{sys.executable}\n"
                "import sys\n"
                'assert sys.argv[1:] == ["mcp"]\n'
                "sys.stdout.buffer.write(sys.stdin.buffer.read())\n"
            )
            fake.chmod(0o755)
            fake_helium = root / "helium"
            fake_helium.write_text(
                f"#!{sys.executable}\n"
                f"import pathlib\npathlib.Path({str(marker)!r}).touch()\n"
            )
            fake_helium.chmod(0o755)
            requests = request_line("initialize", {}, 1) + request_line(
                "tools/list", {}, 2
            )
            completed = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPT),
                    str(fake),
                    str(fake_helium),
                    str(root / "profile"),
                    "/missing-systemd-run",
                ],
                input=requests,
                capture_output=True,
                timeout=10,
            )
            self.assertEqual(completed.returncode, 0, completed.stderr.decode())
            self.assertFalse(marker.exists())
            self.assertEqual(completed.stdout, requests)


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

    def write_fake_helium(self, root, log):
        return self.write_executable(
            root / "helium",
            f"""import pathlib
with pathlib.Path({str(log)!r}).open("a") as f:
    f.write("helium\\n")
""",
        )

    def write_fake_browse(self, root, log, status_body=None):
        if status_body is None:
            status_body = '    print(json.dumps({"connected": "relay" in events and "helium" in events}))\n'
        return self.write_executable(
            root / "browse",
            f"""import json, pathlib, sys
log = pathlib.Path({str(log)!r})
events = log.read_text().splitlines() if log.exists() else []
if sys.argv[1:] == ["tabs"]:
    with log.open("a") as f:
        f.write("relay\\n")
    print(json.dumps({{"tabs": []}}))
elif sys.argv[1:] == ["status", "--json"]:
{status_body}""",
        )

    @contextlib.contextmanager
    def dummy_helium(self, profile_dir):
        dummy = subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(30)", "helium"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            (profile_dir / "SingletonLock").symlink_to(
                f"{socket.gethostname()}-{dummy.pid}"
            )
            yield dummy
        finally:
            dummy.terminate()
            dummy.wait(timeout=5)

    def test_starts_relay_when_helium_already_running(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            profile_dir = root / "browse-profile"
            profile_dir.mkdir()
            log = root / "events.log"
            probes = root / "probes.log"
            fake_browse = self.write_fake_browse(
                root,
                log,
                status_body=f"""    probes = pathlib.Path({str(probes)!r})
    if "relay" in events:
        with probes.open("a") as f:
            f.write("probe\\n")
        count = len(probes.read_text().splitlines())
        print(json.dumps({{"connected": count >= 2}}))
    else:
        print(json.dumps({{"relay": {{"running": False}}}}))
""",
            )
            fake_helium = self.write_fake_helium(root, log)
            with self.dummy_helium(profile_dir):
                self.run_ensure(directory, fake_browse, fake_helium, profile_dir)
            events = log.read_text().splitlines() if log.exists() else []
            self.assertEqual(events, ["relay"])

    def test_starts_relay_before_launching_helium(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            profile_dir = root / "browse-profile"
            profile_dir.mkdir()
            log = root / "events.log"
            fake_browse = self.write_fake_browse(root, log)
            fake_helium = self.write_fake_helium(root, log)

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
            fake_browse = self.write_fake_browse(root, log)
            fake_helium = self.write_fake_helium(root, log)
            with self.dummy_helium(work_profile):
                self.run_ensure(directory, fake_browse, fake_helium, browse_profile)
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
