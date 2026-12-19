"""Test exit status propagation and VNC gating in the claimer shell wrapper."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent


class ClaimExitTest(unittest.TestCase):
    def run_claim(self, epic, gog, extra_env=None):
        bash = shutil.which("bash")
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            state = root / "state"
            (state / "logs").mkdir(parents=True)
            mockbin = root / "bin"
            mockbin.mkdir()
            vnc_args_file = root / "vnc.args"
            node = mockbin / "node"
            node.write_text(
                f"#!{bash}\n"
                'if [ "${FGC_ENABLE_VNC:-0}" = "1" ]; then\n'
                "  for _ in $(seq 1 50); do\n"
                f'    [ -s "{vnc_args_file}" ] && break\n'
                "    sleep 0.05\n"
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
                f"#!{bash}\n"
                f'printf "%s\\n" "$@" > "{vnc_args_file}"\n'
                "sleep 300\n"
            )
            x11vnc.chmod(0o755)
            env = {k: v for k, v in os.environ.items() if k != "FGC_ENABLE_VNC"} | {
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
            vnc_args = (
                vnc_args_file.read_text().splitlines()
                if vnc_args_file.exists()
                else None
            )
            return run, vnc_args

    def test_success(self):
        run, vnc_args = self.run_claim(0, 0)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIsNone(vnc_args)

    def test_transient_failure_is_preserved(self):
        for epic, gog in [(75, 0), (0, 75), (75, 75)]:
            with self.subTest(epic=epic, gog=gog):
                run, vnc_args = self.run_claim(epic, gog)
                self.assertEqual(run.returncode, 75, run.stderr)
                self.assertIsNone(vnc_args)

    def test_permanent_failure_takes_precedence(self):
        for epic, gog in [(1, 75), (75, 1), (1, 0), (0, 1)]:
            with self.subTest(epic=epic, gog=gog):
                run, vnc_args = self.run_claim(epic, gog)
                self.assertEqual(run.returncode, 1, run.stderr)
                self.assertIsNone(vnc_args)

    def test_vnc_disabled_when_explicitly_zero(self):
        run, vnc_args = self.run_claim(0, 0, extra_env={"FGC_ENABLE_VNC": "0"})
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIsNone(vnc_args)

    def test_vnc_opt_in_starts_localhost_single_client(self):
        run, vnc_args = self.run_claim(0, 0, extra_env={"FGC_ENABLE_VNC": "1"})
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIsNotNone(vnc_args)
        self.assertIn("-localhost", vnc_args)
        self.assertIn("-nopw", vnc_args)
        self.assertNotIn("-shared", vnc_args)


if __name__ == "__main__":
    unittest.main()
