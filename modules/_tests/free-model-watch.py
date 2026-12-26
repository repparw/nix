"""Exercise the real free-model watcher with a T3 cache fixture and stubbed Discord."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(sys.argv.pop(1)).read_text()

# writeShellApplication prepends a shebang, `set -o` lines, and a PATH export
# that would shadow the stubs. Drop everything up to and including that
# export line; the harness supplies its own PATH.
LINES = SCRIPT.splitlines()
CUT = next(i for i, line in enumerate(LINES) if line.startswith("export PATH=")) + 1
BODY = "set -euo pipefail\n" + "\n".join(LINES[CUT:])


def instance(ids):
    return {
        "instanceId": "opencode",
        "enabled": True,
        "status": "ready",
        "models": [{"slug": slug} for slug in ids],
    }


INSTANCE = instance(
    (
        "nous-portal/one:free",
        "nous-portal/two:free",
        "opencode/model-a-free",
        "opencode/model-b-free",
        "opencode/model-paid-one",
    )
)
INSTANCE_NEW = instance(
    (
        "nous-portal/one:free",
        "nous-portal/three:free",
        "opencode/model-a-free",
        "opencode/model-b-free",
        "opencode/model-newthing-free",
    )
)
INSTANCE_LOST = instance(("opencode/model-a-free",))
BASELINE = [
    "nous-portal/one:free",
    "nous-portal/two:free",
    "opencode/model-a-free",
    "opencode/model-b-free",
]

ID = """#!/usr/bin/env bash
[ "$*" = "-g repparw" ] || exit 80
echo "$PRIMARY_GID"
"""

SETPRIV = """#!/usr/bin/env bash
[ "$1" = "--reuid=repparw" ] && [ "$2" = "--regid=$PRIMARY_GID" ] &&
  [ "$3" = "--init-groups" ] && [ "$4" = "--" ] || exit 81
shift 4
exec "$@"
"""

NOTIFY = """#!/usr/bin/env bash
action="$*"
printf '%s\\n' "${action//$'\\n'/ }" >> "$CALLS"
case "$1" in
  post)
    if [ "${FAIL_POST:-0}" = 1 ]; then
      echo "discord-notify: POST failed (http 500)" >&2
      exit 1
    fi
    printf 'msg-%s\\n' "$(grep -c '^post ' "$CALLS")" ;;
esac
exit 0
"""


class FreeModelWatch(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="free-model-watch-test-"))
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(self.root)]))
        for name, text in (
            ("id", ID),
            ("setpriv", SETPRIV),
            ("discord-notify", NOTIFY),
        ):
            stub = self.root / "bin" / name
            stub.parent.mkdir(exist_ok=True)
            stub.write_text(
                text.replace("#!/usr/bin/env bash", f"#!{shutil.which('bash')}")
            )
            stub.chmod(0o755)
        self.calls = self.root / "calls"
        self.calls.touch()
        self.env = os.environ | {
            "PATH": f"{self.root / 'bin'}:{os.environ['PATH']}",
            "CALLS": str(self.calls),
            "STATE_DIRECTORY": str(self.root / "state"),
            "HOSTNAME": "test-host",
            "PRIMARY_GID": "7301",
            "T3_OPENCODE_CACHE": str(self.root / "opencode.json"),
        }

    def fixture(self, payload):
        Path(self.env["T3_OPENCODE_CACHE"]).write_text(json.dumps(payload))

    def run_watch(self, *, fail_post=False):
        env = self.env | {"FAIL_POST": "1" if fail_post else "0"}
        return subprocess.run(
            ["bash", str(self.script())], env=env, capture_output=True, text=True
        )

    def script(self):
        path = self.root / "watcher.sh"
        path.write_text(BODY)
        return path

    def actions(self):
        return [line for line in self.calls.read_text().splitlines() if line]

    def snapshot(self):
        return (Path(self.env["STATE_DIRECTORY"]) / "instance-free.list").read_text()

    def assert_unavailable_keeps_baseline(self):
        result = self.run_watch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("T3 OpenCode cache unavailable", result.stderr)
        self.assertEqual(self.snapshot().splitlines(), BASELINE)
        self.assertEqual(self.actions(), [])

    def test_provider_identity_and_primary_group(self):
        self.env["PRIMARY_GID"] = "9202"
        self.fixture(
            instance(("a/vendor/model:free", "b/vendor/model:free", "free/paid"))
        )
        result = self.run_watch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.snapshot().splitlines(), ["a/vendor/model:free", "b/vendor/model:free"]
        )

    def test_empty_or_unqualified_catalog_is_not_a_removal(self):
        self.fixture(INSTANCE)
        self.assertEqual(self.run_watch().returncode, 0)
        for payload in (
            instance(()),
            instance(("model:free",)),
            instance(("ok/model:free", None)),
            instance(("bad/model:free\nextra",)),
            INSTANCE_NEW | {"status": "warning"},
            INSTANCE_NEW | {"enabled": False},
            INSTANCE_NEW | {"instanceId": "other"},
            INSTANCE_LOST | {"modelsIncomplete": True},
            INSTANCE_LOST | {"modelsRetained": True},
            {"models": [{"slug": "vendor/model:free"}]},
        ):
            with self.subTest(payload=payload):
                self.fixture(payload)
                self.assert_unavailable_keeps_baseline()

    def test_appearance_and_disappearance_notify(self):
        self.fixture(INSTANCE)
        baseline = self.run_watch()
        self.assertEqual(baseline.returncode, 0, baseline.stderr)
        self.assertIn("baseline recorded", baseline.stdout)
        self.assertEqual(self.actions(), [])
        self.assertEqual(self.snapshot().splitlines(), BASELINE)

        self.fixture(INSTANCE_NEW)
        result = self.run_watch()
        self.assertEqual(result.returncode, 0, result.stderr)
        posts = [line for line in self.actions() if line.startswith("post ")]
        self.assertEqual(len(posts), 1)
        self.assertIn("free-model catalog changed on test-host", posts[0])
        self.assertIn(
            "new: nous-portal/three:free, opencode/model-newthing-free", posts[0]
        )
        self.assertIn("gone: nous-portal/two:free", posts[0])
        self.assertEqual(
            (Path(self.env["STATE_DIRECTORY"]) / ".free-models.msgid")
            .read_text()
            .strip(),
            "msg-1",
        )

        self.fixture(INSTANCE_LOST)
        result = self.run_watch()
        self.assertEqual(result.returncode, 0, result.stderr)
        posts = [line for line in self.actions() if line.startswith("post ")]
        self.assertEqual(len(posts), 2)
        self.assertIn("gone: nous-portal/one:free", posts[1])
        self.assertIn("nous-portal/three:free", posts[1])
        self.assertIn("opencode/model-b-free", posts[1])
        self.assertIn("opencode/model-newthing-free", posts[1])
        self.assertEqual(
            (Path(self.env["STATE_DIRECTORY"]) / ".free-models.msgid")
            .read_text()
            .strip(),
            "msg-2",
        )
        self.assertEqual(self.actions()[1], "delete msg-1")

    def test_unchanged_catalog_is_silent(self):
        self.fixture(INSTANCE)
        self.assertEqual(self.run_watch().returncode, 0)
        result = self.run_watch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("no free-model catalog change", result.stdout)
        self.assertEqual(
            [line for line in self.actions() if line.startswith(("post", "delete"))], []
        )

    def test_catalog_diff_uses_the_snapshot_collation(self):
        self.env["LC_ALL"] = "en_US.UTF-8"
        sorted_names = subprocess.run(
            ["sort"],
            input="nous-portal/Z:free\nnous-portal/a:free\n",
            env=self.env,
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertEqual(
            sorted_names.stdout, "nous-portal/a:free\nnous-portal/Z:free\n"
        )
        self.fixture(instance(("nous-portal/Z:free", "nous-portal/a:free")))
        baseline = self.run_watch()
        self.assertEqual(baseline.returncode, 0, baseline.stderr)
        self.fixture(instance(("nous-portal/Z:free", "nous-portal/b:free")))
        result = self.run_watch()
        self.assertEqual(result.returncode, 0, result.stderr)
        posts = [line for line in self.actions() if line.startswith("post ")]
        self.assertEqual(len(posts), 1)
        self.assertIn("new: nous-portal/b:free; gone: nous-portal/a:free", posts[0])
        self.assertNotIn("Z:free", posts[0])
        self.assertEqual(
            (Path(self.env["STATE_DIRECTORY"]) / "instance-free.list").read_text(),
            "nous-portal/Z:free\nnous-portal/b:free\n",
        )

    def test_ambient_host_locale_cannot_break_the_diff(self):
        """The unit inherits the host locale without LC_ALL (alpha runs with
        LANG=en_IE.UTF-8, LC_MONETARY=es_AR.UTF-8), while every snapshot is
        recorded in C order. comm settles "sorted" using the collation of the
        locale it is handed, so under a host locale a C-collated snapshot is
        reported as "not in sorted order" and the service fails every run."""

        for var in ("LC_ALL", "LC_COLLATE", "LANGUAGE"):
            self.env.pop(var, None)
        self.env["LANG"] = "en_IE.UTF-8"
        self.env["LC_MONETARY"] = "es_AR.UTF-8"
        self.fixture(
            instance(("opencode/Z-free", "opencode/a-free", "opencode/b-free"))
        )
        baseline = self.run_watch()
        self.assertEqual(baseline.returncode, 0, baseline.stderr)
        self.fixture(instance(("opencode/Z-free", "opencode/b-free")))
        result = self.run_watch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("not in sorted order", result.stderr)
        posts = [line for line in self.actions() if line.startswith("post ")]
        self.assertEqual(len(posts), 1)
        self.assertIn("gone: opencode/a-free", posts[0])
        self.assertNotIn("Z-free", posts[0])
        self.assertEqual(
            (Path(self.env["STATE_DIRECTORY"]) / "instance-free.list").read_text(),
            "opencode/Z-free\nopencode/b-free\n",
        )

    def test_large_catalog_change_keeps_the_notification_bounded(self):
        self.fixture(INSTANCE)
        self.assertEqual(self.run_watch().returncode, 0)
        self.fixture(
            instance([f"opencode/{'long-name-' * 15}{n:04}-free" for n in range(1000)])
        )
        result = self.run_watch()
        self.assertEqual(result.returncode, 0, result.stderr)
        posts = [line for line in self.actions() if line.startswith("post ")]
        self.assertEqual(len(posts), 1)
        self.assertLessEqual(len(posts[0]), 2000)

    def test_missing_or_malformed_cache_recovers_on_next_run(self):
        cache = Path(self.env["T3_OPENCODE_CACHE"])
        self.assertEqual(self.run_watch().returncode, 0)
        self.assertFalse(
            (Path(self.env["STATE_DIRECTORY"]) / "instance-free.list").exists()
        )
        self.fixture(INSTANCE)
        self.assertEqual(self.run_watch().returncode, 0)
        cache.unlink()
        self.assert_unavailable_keeps_baseline()
        cache.write_text(json.dumps(INSTANCE_NEW)[:-5])
        self.assert_unavailable_keeps_baseline()
        cache.write_text(json.dumps(INSTANCE_NEW) * 2)
        self.assert_unavailable_keeps_baseline()

        self.fixture(INSTANCE_NEW | {"checkedAt": "2000-01-01T00:00:00Z"})
        result = self.run_watch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.actions()), 1)
        self.assertIn("opencode/model-newthing-free", self.snapshot())

    def test_empty_free_model_list_reports_removals(self):
        self.fixture(INSTANCE)
        self.assertEqual(self.run_watch().returncode, 0)
        self.calls.write_text("")
        self.fixture(instance(("opencode/paid",)))
        result = self.run_watch()
        self.assertEqual(result.returncode, 0, result.stderr)
        posts = [line for line in self.actions() if line.startswith("post ")]
        self.assertEqual(len(posts), 1)
        self.assertIn("gone: nous-portal/one:free", posts[0])
        self.assertEqual(self.snapshot(), "")

    def test_post_failure_leaves_state_without_msgid(self):
        self.fixture(INSTANCE)
        self.assertEqual(self.run_watch().returncode, 0)

        self.fixture(INSTANCE_NEW)
        result = self.run_watch(fail_post=True)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("announcing the catalog change failed", result.stderr)
        self.assertFalse(
            (Path(self.env["STATE_DIRECTORY"]) / ".free-models.msgid").exists()
        )
        self.assertEqual(self.snapshot().splitlines(), BASELINE)
        result = self.run_watch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            len([line for line in self.actions() if line.startswith("post")]), 2
        )
        self.assertIn("model-newthing-free", self.snapshot())


if __name__ == "__main__":
    unittest.main()
