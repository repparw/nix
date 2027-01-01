import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().with_name("claim.sh")


class ClaimTest(unittest.TestCase):
    def claim(self, code, show="0", vnc=None):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            logs = root / "logs"
            logs.mkdir()
            env = {
                "PATH": f"{root}:{os.environ['PATH']}",
                "FGC_STATE_DIR": root,
                "FGC_CLAIMER_DIR": root,
                "SHOW": show,
                "INVOCATION_ID": "attempt",
            }
            if vnc is not None:
                env["FGC_ENABLE_VNC"] = vnc
            enabled = show == vnc == "1"
            bash = shutil.which("bash")
            node = root / "node"
            node.write_text(
                f"#!{bash}\n"
                '[[ "$1" == "$FGC_CLAIMER_DIR/gog.js" ]] || exit 99\n'
                f'[[ "$SHOW" == "{show}" ]] || exit 98\n'
                '[[ "$SHOW" != 1 || -S /tmp/.X11-unix/X${DISPLAY#:} ]] || exit 97\n'
                'if [[ "$SHOW" == 1 && "$FGC_ENABLE_VNC" == 1 ]]; then\n'
                "  for i in {1..100}; do [[ -s vnc ]] && break; sleep 0.02; done\n"
                "fi\n"
                'echo "$DISPLAY"\n'
                f"exit {code}\n"
            )
            node.chmod(0o755)
            server = root / "x11vnc"
            server.write_text(
                f'#!{bash}\necho "$$ $*" >vnc\nexec sleep 10 >/dev/null 2>&1\n'
            )
            server.chmod(0o755)
            result = subprocess.run(
                [bash, SCRIPT],
                cwd=root,
                env=env,
                timeout=15,
                capture_output=True,
                text=True,
            )
            self.assertEqual(
                result.returncode, code if code in (0, 75) else 1, result.stderr
            )
            self.assertEqual(
                (logs / "gog.status").read_text().strip(), f"attempt {code}"
            )
            display = (logs / "gog.log").read_text().strip()
            self.assertRegex(display, r"^:\d+$" if show == "1" else "^$")
            record = root / "vnc"
            self.assertEqual(record.exists(), enabled)
            if enabled:
                pid, *args = record.read_text().split()
                self.assertEqual(args[args.index("-display") + 1], display)
                self.assertIn("-localhost", args)
                with self.assertRaises(ProcessLookupError):
                    os.kill(int(pid), 0)

    def test_headless(self):
        self.claim(0)
        self.claim(75)
        self.claim(2, vnc="1")

    def test_isolated_display_and_vnc_cleanup(self):
        self.claim(0, show="1")
        self.claim(75, show="1", vnc="0")
        self.claim(0, show="1", vnc="1")
        self.claim(75, show="1", vnc="1")


if __name__ == "__main__":
    unittest.main()
