"""Test exit status propagation from the claimer shell wrapper."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent


class ClaimExitTest(unittest.TestCase):
    def run_claim(self, epic, gog):
        bash = shutil.which("bash")
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            state = root / "state"
            (state / "logs").mkdir(parents=True)
            mockbin = root / "bin"
            mockbin.mkdir()
            node = mockbin / "node"
            node.write_text(
                f"#!{bash}\n"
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
            x11vnc.write_text(f"#!{bash}\nexit 99\n")
            x11vnc.chmod(0o755)
            env = os.environ | {
                "PATH": str(mockbin) + os.pathsep + os.environ["PATH"],
                "FGC_STATE_DIR": str(state),
                "FGC_CLAIMER_DIR": "/dummy/claimer",
                "SHOW": "0",
                "EPIC_EXIT": str(epic),
                "GOG_EXIT": str(gog),
            }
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
            return run

    def test_success(self):
        run = self.run_claim(0, 0)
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
