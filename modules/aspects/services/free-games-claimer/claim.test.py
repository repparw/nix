"""Test exit status propagation and VNC gating in the claimer shell wrapper."""

import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent


class ClaimExitTest(unittest.TestCase):
    def run_claim(self, epic, gog, extra_env=None, wait_for_vnc=False):
        bash = shutil.which("bash")
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            state = root / "state"
            (state / "logs").mkdir(parents=True)
            mockbin = root / "bin"
            mockbin.mkdir()
            vnc_record = root / "vnc-record.json"
            node = mockbin / "node"
            wait_snippet = ""
            if wait_for_vnc:
                wait_snippet = (
                    'for _ in $(seq 1 100); do\n'
                    f'  [ -f "{vnc_record}" ] && break\n'
                    "  sleep 0.02\n"
                    "done\n"
                )
            node.write_text(
                f"#!{bash}\n"
                f"{wait_snippet}"
                'case "$1" in\n'
                '  *epic-games.js) echo epic; exit "$EPIC_EXIT";;\n'
                '  *gog.js) echo gog; exit "$GOG_EXIT";;\n'
                "  *) exit 99;;\n"
                "esac\n"
            )
            node.chmod(0o755)
            xvfb = mockbin / "Xvfb"
            xvfb.write_text(
                f"#!{bash}\n"
                f"exec {sys.executable} -c '\n"
                "import os, socket, time\n"
                'os.makedirs("/tmp/.X11-unix", exist_ok=True)\n'
                "try:\n"
                '    os.unlink("/tmp/.X11-unix/X99")\n'
                "except FileNotFoundError:\n"
                "    pass\n"
                "s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)\n"
                's.bind("/tmp/.X11-unix/X99")\n'
                "s.listen(1)\n"
                "time.sleep(300)\n"
                "'\n"
            )
            xvfb.chmod(0o755)
            x11vnc = mockbin / "x11vnc"
            x11vnc.write_text(
                f"#!{bash}\n"
                f"exec {sys.executable} -c '\n"
                "import json, os, pathlib, stat, sys\n"
                "args = sys.argv[1:]\n"
                "passwd_info = None\n"
                'if "-passwdfile" in args:\n'
                '    p = pathlib.Path(args[args.index("-passwdfile") + 1])\n'
                "    st = p.stat()\n"
                "    passwd_info = {\n"
                '        "path": str(p),\n'
                '        "mode": stat.S_IMODE(st.st_mode),\n'
                '        "content": p.read_text(),\n'
                "    }\n"
                f'tmp = pathlib.Path("{vnc_record}.tmp")\n'
                'tmp.write_text(json.dumps({"args": args, "passwd": passwd_info}))\n'
                f'tmp.rename("{vnc_record}")\n'
                '\' "$@"\n'
            )
            x11vnc.chmod(0o755)
            env = {
                k: v for k, v in os.environ.items() if k != "FGC_ENABLE_VNC"
            } | {
                "PATH": str(mockbin) + os.pathsep + os.environ["PATH"],
                "FGC_STATE_DIR": str(state),
                "FGC_CLAIMER_DIR": "/dummy/claimer",
                "SHOW": "0",
                "EPIC_EXIT": str(epic),
                "GOG_EXIT": str(gog),
            }
            if extra_env:
                env.update(extra_env)
            run = subprocess.run(
                ["bash", str(ROOT / "claim.sh")],
                env=env,
                text=True,
                capture_output=True,
            )
            self.assertEqual(
                (state / "logs" / "epic-games.status").read_text().strip(), str(epic)
            )
            self.assertEqual(
                (state / "logs" / "gog.status").read_text().strip(), str(gog)
            )
            vnc_data = (
                json.loads(vnc_record.read_text()) if vnc_record.exists() else None
            )
            passwd_leftover = (state / "vnc.passwd").exists()
            return run, vnc_data, passwd_leftover, state

    def test_success(self):
        run, vnc_data, passwd_leftover, _ = self.run_claim(0, 0)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIsNone(vnc_data)
        self.assertFalse(passwd_leftover)

    def test_transient_failure_is_preserved(self):
        for epic, gog in [(75, 0), (0, 75), (75, 75)]:
            with self.subTest(epic=epic, gog=gog):
                run, vnc_data, passwd_leftover, _ = self.run_claim(epic, gog)
                self.assertEqual(run.returncode, 75, run.stderr)
                self.assertIsNone(vnc_data)
                self.assertFalse(passwd_leftover)

    def test_permanent_failure_takes_precedence(self):
        for epic, gog in [(1, 75), (75, 1), (1, 0), (0, 1)]:
            with self.subTest(epic=epic, gog=gog):
                run, vnc_data, passwd_leftover, _ = self.run_claim(epic, gog)
                self.assertEqual(run.returncode, 1, run.stderr)
                self.assertIsNone(vnc_data)
                self.assertFalse(passwd_leftover)

    def test_vnc_disabled_when_explicitly_zero(self):
        run, vnc_data, passwd_leftover, _ = self.run_claim(
            0, 0, extra_env={"FGC_ENABLE_VNC": "0"}
        )
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIsNone(vnc_data)
        self.assertFalse(passwd_leftover)

    def test_vnc_opt_in_requires_auth_and_cleans_up(self):
        for epic, gog, expected_rc in [(0, 0, 0), (1, 0, 1)]:
            with self.subTest(epic=epic, gog=gog):
                run, vnc_data, passwd_leftover, state = self.run_claim(
                    epic,
                    gog,
                    extra_env={"FGC_ENABLE_VNC": "1"},
                    wait_for_vnc=True,
                )
                self.assertEqual(run.returncode, expected_rc, run.stderr)
                self.assertIsNotNone(vnc_data)
                args = vnc_data["args"]
                self.assertNotIn("-nopw", args)
                self.assertNotIn("-shared", args)
                self.assertIn("-localhost", args)
                self.assertIn("-passwdfile", args)
                passwd = vnc_data["passwd"]
                self.assertIsNotNone(passwd)
                self.assertEqual(passwd["path"], str(state / "vnc.passwd"))
                self.assertEqual(passwd["mode"], stat.S_IRUSR | stat.S_IWUSR)
                self.assertEqual(len(passwd["content"].strip()), 8)
                self.assertFalse(passwd_leftover)


if __name__ == "__main__":
    unittest.main()
