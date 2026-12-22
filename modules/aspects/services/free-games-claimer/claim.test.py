"""Test exit status propagation from the claimer shell wrapper."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parent


class ClaimExitTest(unittest.TestCase):
    def run_claim(self, epic, gog, enable_vnc=None):
        bash = shutil.which("bash")
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            state = root / "state"
            (state / "logs").mkdir(parents=True)
            mockbin = root / "bin"
            mockbin.mkdir()
            vnc_pidfile = root / "x11vnc.pid"
            node = mockbin / "node"
            node.write_text(
                f"#!{bash}\n"
                'if [ -n "${WAIT_FOR_VNC_PIDFILE:-}" ]; then\n'
                "  for _ in $(seq 1 100); do\n"
                '    [ -s "$WAIT_FOR_VNC_PIDFILE" ] && break\n'
                "    sleep 0.02\n"
                "  done\n"
                "fi\n"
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
                f'#!{bash}\nprintf "%s\\n" "$$" > "{vnc_pidfile}"\nexec sleep 300\n'
            )
            x11vnc.chmod(0o755)
            env = {k: v for k, v in os.environ.items() if k != "FGC_ENABLE_VNC"}
            env |= {
                "PATH": str(mockbin) + os.pathsep + os.environ["PATH"],
                "FGC_STATE_DIR": str(state),
                "FGC_CLAIMER_DIR": "/dummy/claimer",
                "SHOW": "0",
                "EPIC_EXIT": str(epic),
                "GOG_EXIT": str(gog),
            }
            if enable_vnc is not None:
                env["FGC_ENABLE_VNC"] = enable_vnc
            if enable_vnc == "1":
                env["WAIT_FOR_VNC_PIDFILE"] = str(vnc_pidfile)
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
            if enable_vnc == "1":
                self.assertTrue(vnc_pidfile.exists(), "x11vnc did not start on opt-in")
                vnc_pid = int(vnc_pidfile.read_text().strip())
                deadline = time.monotonic() + 2.0
                while time.monotonic() < deadline:
                    try:
                        os.kill(vnc_pid, 0)
                    except ProcessLookupError:
                        break
                    time.sleep(0.02)
                else:
                    os.kill(vnc_pid, 9)
                    self.fail(f"x11vnc (pid {vnc_pid}) did not exit on cleanup")
            else:
                self.assertFalse(
                    vnc_pidfile.exists(), "x11vnc started without FGC_ENABLE_VNC=1"
                )
            return run

    def test_success(self):
        run = self.run_claim(0, 0)
        self.assertEqual(run.returncode, 0, run.stderr)

    def test_vnc_starts_only_on_opt_in_and_exits_on_cleanup(self):
        for enable_vnc in (None, "0", "1"):
            with self.subTest(enable_vnc=enable_vnc):
                run = self.run_claim(0, 0, enable_vnc=enable_vnc)
                self.assertEqual(run.returncode, 0, run.stderr)

    def test_transient_failure_is_preserved(self):
        for epic, gog in [(75, 0), (0, 75), (75, 75)]:
            with self.subTest(epic=epic, gog=gog):
                run = self.run_claim(epic, gog)
                self.assertEqual(run.returncode, 75, run.stderr)

    def test_permanent_failure_takes_precedence(self):
        for epic, gog in [(1, 75), (75, 1), (1, 0), (0, 1)]:
            with self.subTest(epic=epic, gog=gog):
                run = self.run_claim(epic, gog)
                self.assertEqual(run.returncode, 1, run.stderr)


if __name__ == "__main__":
    unittest.main()
