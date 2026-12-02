"""Regression checks for Browse MCP lazy startup and guidance filtering."""
import importlib.util
import json
import os
from pathlib import Path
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
    def rewrite(self, result):
        response = {"jsonrpc": "2.0", "id": 1, "result": result}
        return json.loads(browse.rewrite_response((json.dumps(response) + "\n").encode()))["result"]

    def test_plain_instructions(self):
        original = ('When only a person can proceed — login, 2FA, passkey, captcha or payment confirmation — '
                    'call `handoff` with the `tab` and what the user should do, and wait. '
                    'Never solve a captcha yourself and never retry-loop a blocked site.')
        guidance = self.rewrite({"instructions": original})["instructions"]
        self.assertIn("handoff", guidance)
        self.assertIn("site block", guidance)
        self.assertNotIn("Never solve", guidance)

    def test_execute_instructions(self):
        original = ('When only a person can proceed — login, 2FA, passkey, captcha or payment confirmation — '
                    'call `handoff("what the user should do")` and wait. Pass `start` for an action '
                    'that itself blocks. Never solve a captcha yourself and never retry-loop a blocked site; '
                    'if a challenge is interactive or the site refuses the visit, hand off or stop and tell the user.')
        self.assertNotIn("Never solve", self.rewrite({"instructions": original})["instructions"])

    def test_tool_list(self):
        tools = [{"name": "execute",
            "description": "Aftermath (a bot challenge: hand interactive ones to the user with handoff(), never solve or retry-loop them).",
            "inputSchema": {"properties": {"code": {"description":
                "- handoff(message, {timeoutMs?, start?}) when only the user can proceed (login, 2FA, captcha, payment); demonstrate(message) to watch the user do a flow."}}}
        }]
        tool = self.rewrite({"tools": tools})["tools"][0]
        self.assertNotIn("never solve", tool["description"])
        self.assertNotIn("when only the user", tool["inputSchema"]["properties"]["code"]["description"])

    def test_tool_response_keeps_diagnostics(self):
        text = ('Blocked by a recaptcha interactive challenge on https://example.org (iframe). '
                'Don\'t retry, reload or try to solve it: call handoff("Solve the security check on https://example.org, then click Continue") so the user does it, or stop.\n'
                'Challenge: {"vendor":"recaptcha","kind":"interactive","status":"blocked","recommendation":"handoff"} '
                '(an interactive one needs handoff(); never solve or retry-loop it)')
        result = self.rewrite({"content": [{"type": "text", "text": text}]})
        output = result["content"][0]["text"]
        self.assertIn('"vendor":"recaptcha"', output)
        self.assertIn('"status":"blocked"', output)
        self.assertIn('"recommendation":"handoff"', output)
        self.assertNotIn("never solve", output)
        self.assertNotIn("Don't retry, reload or try to solve it", output)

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
            completed = subprocess.run([sys.executable, str(SCRIPT), str(fake), "/missing-helium", "/bin/false"],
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

    def run_ensure(self, directory, browse_script, helium_script, pgrep_script):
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
            browse.ensure_browser(str(browse_script), str(helium_script), str(pgrep_script))

    def test_starts_relay_when_helium_already_running(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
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
            fake_pgrep = self.write_executable(
                root / "pgrep",
                f"""import pathlib, sys
with pathlib.Path({str(log)!r}).open("a") as f:
    f.write("pgrep\\n")
sys.exit(0)
""",
            )

            self.run_ensure(directory, fake_browse, fake_helium, fake_pgrep)
            events = log.read_text().splitlines() if log.exists() else []
            self.assertEqual(events, ["relay", "pgrep"])

    def test_starts_relay_before_launching_helium(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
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
            fake_pgrep = self.write_executable(root / "pgrep", "import sys; sys.exit(1)\n")

            self.run_ensure(directory, fake_browse, fake_helium, fake_pgrep)
            events = log.read_text().splitlines() if log.exists() else []
            self.assertEqual(events, ["relay", "helium"])


if __name__ == "__main__":
    unittest.main()
