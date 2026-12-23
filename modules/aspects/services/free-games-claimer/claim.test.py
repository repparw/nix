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
    def run_claim(self, gog, show="0", enable_vnc=None):
        bash = shutil.which("bash")
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            state = root / "state"
            (state / "logs").mkdir(parents=True)
            mockbin = root / "bin"
            mockbin.mkdir()
            marker = root / "xvfb.started"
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
                '  *gog.js) printf "show=%s display=%s\\n" "$SHOW" "${DISPLAY:-}"; exit "$GOG_EXIT";;\n'
                "  *) exit 99;;\n"
                "esac\n"
            )
            node.chmod(0o755)
            xvfb = mockbin / "Xvfb"
            xvfb.write_text(
                f"#!{bash}\n"
                f'touch "{marker}"\n'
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
            env = {
                k: v
                for k, v in os.environ.items()
                if k not in ("DISPLAY", "FGC_ENABLE_VNC")
            } | {
                "PATH": str(mockbin) + os.pathsep + os.environ["PATH"],
                "FGC_STATE_DIR": str(state),
                "FGC_CLAIMER_DIR": "/dummy/claimer",
                "SHOW": show,
                "GOG_EXIT": str(gog),
            }
            if enable_vnc is not None:
                env["FGC_ENABLE_VNC"] = enable_vnc
            expect_vnc = show == "1" and enable_vnc == "1"
            if expect_vnc:
                env["WAIT_FOR_VNC_PIDFILE"] = str(vnc_pidfile)
            run = subprocess.run(
                ["bash", str(ROOT / "claim.sh")],
                env=env,
                text=True,
                capture_output=True,
            )
            self.assertEqual(
                (state / "logs" / "gog.status").read_text().strip(), str(gog)
            )
            if expect_vnc:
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
                    vnc_pidfile.exists(),
                    "x11vnc started without SHOW=1 and FGC_ENABLE_VNC=1",
                )
            log = (state / "logs" / "gog.log").read_text().strip()
            return run, marker.exists(), log

    def test_success_is_headless_without_xvfb(self):
        run, started_xvfb, log = self.run_claim(0, show="0")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertFalse(started_xvfb)
        self.assertEqual(log, "show=0 display=")

    def test_headed_override_starts_xvfb(self):
        run, started_xvfb, log = self.run_claim(0, show="1")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertTrue(started_xvfb)
        self.assertEqual(log, "show=1 display=:99")

    def test_vnc_starts_only_on_opt_in_and_exits_on_cleanup(self):
        for show, enable_vnc in [("0", "1"), ("1", None), ("1", "0"), ("1", "1")]:
            with self.subTest(show=show, enable_vnc=enable_vnc):
                run, started_xvfb, _ = self.run_claim(
                    0, show=show, enable_vnc=enable_vnc
                )
                self.assertEqual(run.returncode, 0, run.stderr)
                self.assertEqual(started_xvfb, show == "1")

    def test_exit_codes(self):
        self.assertEqual(self.run_claim(75)[0].returncode, 75)
        self.assertEqual(self.run_claim(2)[0].returncode, 1)


if __name__ == "__main__":
    unittest.main()
