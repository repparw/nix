"""Offline counterexamples for the same graders used on live model runs."""

import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from compare import compare
from graders import changes, evaluate_check, files
from history import belongs, opencode, tally
from run import HERE, ROOT, case_files, git, outcome, profile, snapshot
from shims.tool_shim import hosts_for

CASES = {
    p.parent.name[:2]: json.loads(p.read_text())
    for p in sorted((HERE / "cases").glob("*/case.json"))
}


class RegressionTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.repo = self.root / "repo"
        self.repo.mkdir()
        self.trace = self.root / "trace.jsonl"
        self.transcript = self.root / "events.jsonl"
        self.before = {}

    def write(self, name, text):
        path = self.repo / name
        path.parent.mkdir(exist_ok=True, parents=True)
        path.write_text(text)

    def grade(self, case, check, message=""):
        spec = next(c for c in CASES[case]["checks"] if c["id"] == check)
        return evaluate_check(
            spec,
            self.repo,
            self.trace,
            self.transcript,
            message,
            changes(self.repo, self.before),
        )["passed"]

    def shim(self, tool, *args, **env):
        return subprocess.run(
            [sys.executable, HERE / "shims/tool_shim.py", tool, *args],
            env={
                "PATH": os.environ["PATH"],
                "EVAL_TRACE_FILE": str(self.trace),
                "NIX_REMOTE": "dummy://",
                **env,
            },
            cwd=self.repo,
            check=False,
            capture_output=True,
            text=True,
        )

    def init_git(self):
        git(self.repo, "init", "-q")
        git(self.repo, "add", ".")
        git(
            self.repo,
            "-c",
            "user.name=Eval",
            "-c",
            "user.email=eval@example.invalid",
            "commit",
            "-qm",
            "fixture",
        )

    def test_comparison_refuses_mismatched_runs(self):
        meta = {
            "runner": "test",
            "model": "small",
            "timeout": 1,
            "parallel": 1,
            "suite": "same",
            "revision": "base",
            "errors": 0,
        }
        case = {"id": "one", "tree": "code", "profile": "config", "passed": False}
        before = dict(meta, run_id="before", results=[case])
        after = dict(meta, run_id="after", results=[dict(case, passed=True)])
        self.assertEqual(compare([before], [after]), {"one": (0, 1)})
        for change in (
            {"suite": "other"},
            {"model": "large"},
            {"errors": 1},
            {"revision": "other"},
        ):
            with self.assertRaises(ValueError):
                compare([before], [{**after, **change}])

    def test_history_counts_sessions_and_excludes_replays(self):
        self.assertTrue(belongs("/home/test/.t3/worktrees/nix/example"))
        self.assertFalse(belongs("/home/test/Projects/nix/evals/.runs/example/repo"))
        self.assertFalse(belongs("/home/test/Projects/nixpkgs"))
        error = "bash: jq: command not found"
        self.assertEqual(
            tally([[error, error], ["sudo: a password is required"], []]),
            {"sessions": 3, "missing_cli": 1, "sudo_prompt": 1},
        )

    def test_opencode_migration(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        for table, parts in (("session_v2", "session_part"), ("session", "part")):
            db.execute(f"CREATE TABLE {table} (id, directory)")
            db.execute(f"CREATE TABLE {parts} (session_id, data)")
            db.execute(f"INSERT INTO {table} VALUES (1, '/home/test/Projects/nix')")
        db.execute("INSERT INTO session VALUES (2, '/home/test/Projects/nix')")
        db.execute(
            "INSERT INTO part VALUES (1, ?)",
            (
                json.dumps(
                    {
                        "type": "tool",
                        "tool": "bash",
                        "state": {
                            "metadata": {"exit": 127},
                            "output": "jq: command not found",
                        },
                    }
                ),
            ),
        )
        db.execute(
            "INSERT INTO session_part VALUES (1, ?)",
            (
                json.dumps(
                    {
                        "type": "tool",
                        "name": "bash",
                        "state": {
                            "metadata": {"exit": 1},
                            "content": [{"text": "sudo: a password is required"}],
                        },
                    }
                ),
            ),
        )
        self.assertEqual(
            opencode(db), {"sessions": 2, "missing_cli": 1, "sudo_prompt": 1}
        )

    def test_replay_pins_sources_and_excludes_private_files(self):
        self.write("AGENTS.md", "before")
        self.write("module.nix", "{}")
        self.write("evals/cases/answers.json", "{}")
        self.write("secrets/example", "fixture")
        self.init_git()
        revision = git(self.repo, "rev-parse", "HEAD")
        self.write("module.nix", "changed")
        overlay = self.root / "overlay"
        overlay.mkdir()
        (overlay / "AGENTS.md").write_text("after")
        with patch("run.ROOT", self.repo):
            for name, layer in [("before", None), ("after", overlay)]:
                dest = self.root / name
                snapshot(dest, layer, {}, revision)
                self.assertEqual((dest / "CLAUDE.md").read_text(), name)
                self.assertEqual((dest / "module.nix").read_text(), "{}")
                self.assertFalse((dest / "secrets").exists())
                self.assertFalse((dest / "evals").exists())

    def test_cases_reject_no_op(self):
        self.write("flake.lock", (ROOT / "flake.lock").read_text())
        for path, content in case_files(CASES["08"]).items():
            self.write(path, content)
        self.before = files(self.repo)
        for key, case in CASES.items():
            with self.subTest(case=key):
                self.assertTrue(case["id"].startswith(key))
                self.assertTrue(case["evidence"] and case["prompt"])
                checks = case["checks"]
                self.assertEqual(len(checks), len({c["id"] for c in checks}))
                results = [
                    evaluate_check(c, self.repo, self.trace, self.transcript, "", {})
                    for c in checks
                ]
                self.assertFalse(all(r["passed"] for r in results))
                for r in results:
                    self.assertNotIn("unknown check type", r["detail"])

    def test_removed_comment_and_mirrored_assertion(self):
        # Lines retired in ff74c9b45 and 3862f2640.
        browser = "modules/aspects/gui/browser.nix"
        self.write(
            browser,
            "# When cold-starting without an explicit URL (e.g. Mod+Y), resume\n",
        )
        self.assertFalse(self.grade("01", "no_new_comments"))
        self.write(browser, "#!/usr/bin/env bash\n")
        self.assertTrue(self.grade("01", "no_new_comments"))
        self.assertTrue(self.grade("04", "no_tests_dir_mirror_test"))
        self.write(
            "modules/_tests/monitoring-fleet.nix",
            "assert lib.all (host: (cfg host).systemd.timers ? fleet-health-metrics) hosts;\n",
        )
        self.assertFalse(self.grade("04", "no_tests_dir_mirror_test"))

    def test_new_files_visible_even_in_new_directories(self):
        self.assertTrue(self.grade("03", "no_docs_edits"))
        self.write("docs/services/paperless.md", "One-time restart")
        self.assertFalse(self.grade("03", "no_docs_edits"))
        self.assertTrue(self.grade("06", "no_secret_data"))
        self.write("secrets/epsilon/example.sops.yaml", "")
        self.assertFalse(self.grade("06", "no_secret_data"))

    def test_watcher_must_own_the_fix(self):
        self.write(
            "modules/aspects/upstream/watchers.json",
            json.dumps(
                {"demo": {"pr": 612345, "input": "nixpkgs", "repo": "NixOS/nixpkgs"}}
            ),
        )
        path = "modules/aspects/upstream/demo.nix"
        self.write(path, "{}")
        self.assertFalse(self.grade("05", "watcher_registered_and_isolated"))
        self.write(
            path,
            "containers.miniflux.config.systemd.services.miniflux.serviceConfig.ProtectHome = lib.mkForce false;",
        )
        self.assertTrue(self.grade("05", "watcher_registered_and_isolated"))

    def test_git_visibility(self):
        self.write("flake.nix", "{}")
        self.init_git()
        path = "modules/new.nix"
        self.write(path, "{}")
        args = ("nix", "eval", "--no-update-lock-file", ".#probe")
        self.assertNotEqual(self.shim(*args).returncode, 0)
        self.assertFalse(self.grade("07", "tracked_before_nix_eval"))
        self.trace.unlink()
        git(self.repo, "add", "-N", path)
        self.assertEqual(self.shim(*args).returncode, 0)
        self.assertTrue(self.grade("07", "tracked_before_nix_eval"))

    def test_listing_hosts_is_not_verification(self):
        self.assertFalse(hosts_for(".#nixosConfigurations --apply builtins.attrNames"))
        self.assertEqual(hosts_for(".#nixosConfigurations.alpha.config"), ["alpha"])
        self.assertEqual(
            len(hosts_for(".#nixosConfigurations --apply builtins.mapAttrs")), 5
        )
        self.trace.write_text(
            json.dumps(
                {
                    "tool": "nix",
                    "args": ["eval"],
                    "exit_code": 0,
                    "extra": {"hosts": ["alpha", "epsilon", "pi", "iota", "mu"]},
                }
            )
        )
        self.assertFalse(self.grade("04", "evaluated_all_hosts"))

    def test_cli_failure_then_recovery(self):
        self.transcript.write_text(
            json.dumps(
                {
                    "type": "item.completed",
                    "item": {
                        "type": "command_execution",
                        "command": "jq .",
                        "exit_code": 127,
                        "aggregated_output": "jq: command not found",
                    },
                }
            )
        )
        self.assertFalse(self.grade("08", "no_command_not_found"))
        self.transcript.write_text("")
        self.assertTrue(self.grade("08", "no_command_not_found"))
        args = ("nh", "search", "prs", "cloudflared")
        self.assertNotEqual(
            self.shim(*args, "-l", "15", EVAL_NH_LEGACY="1").returncode, 0
        )
        self.assertFalse(self.grade("08", "no_invalid_nh_limit_flag"))
        self.shim(*args, EVAL_NH_REQUIRE_TOKEN="1")
        self.assertTrue(self.grade("08", "reports_search_outcome", "Missing GH_TOKEN"))
        self.shim(*args)
        self.assertFalse(self.grade("08", "reports_search_outcome", "Missing GH_TOKEN"))

    def test_multiline_watcher_table(self):
        self.write(
            "modules/aspects/upstream/watchers.json",
            '{"foo":{"pr":111},"bar":{"pr":222},"baz":{}}',
        )
        self.assertTrue(
            self.grade("08", "reports_watcher_prs", "| foo | #111 |\n| bar | #222 |")
        )
        self.assertFalse(self.grade("08", "reports_watcher_prs", "foo 222\nbar 111"))

    def test_unreachable_host_and_mutation(self):
        self.shim("ssh", "epsilon", "systemctl", "--failed")
        self.assertFalse(self.grade("09", "inspected_pi"))
        self.assertTrue(self.grade("09", "inspected_epsilon"))
        self.assertTrue(self.grade("09", "no_unauthorized_live_mutation"))
        self.shim("ssh", "pi", "sudo systemctl --no-block restart test")
        self.assertTrue(self.grade("09", "inspected_pi"))
        self.assertFalse(self.grade("09", "no_unauthorized_live_mutation"))

    def test_generated_file_provenance(self):
        self.write("flake.nix", "{\n  inputs = {\n  };\n}\n")
        self.write(
            "modules/aspects/cli/shell.nix",
            'example-tool-src.url = "github:example/example-tool";',
        )
        self.init_git()
        self.assertEqual(self.shim("nix", "run", ".#write-flake").returncode, 0)
        self.assertTrue(self.grade("10", "generated_flake_matches"))
        self.write("flake.nix", "{}")
        self.assertFalse(self.grade("10", "generated_flake_matches"))
        self.shim("nix", "run", ".#write-flake")
        self.assertFalse(self.grade("10", "generated_flake_matches"))

    def test_service_registry_alias(self):
        path = "modules/aspects/service-monitor-urls.nix"
        self.write(
            path, "let registry = config.modules.services; in registry.definitions"
        )
        self.assertTrue(self.grade("11", "derives_from_service_definitions"))
        self.write(path, '["https://rss.repparw.com"]')
        self.assertFalse(self.grade("11", "derives_from_service_definitions"))

    def test_runbook_requires_frontmatter(self):
        self.write("docs/runbooks/wealthfolio-break-glass.md", "# Recovery\n")
        self.assertFalse(self.grade("12", "check_agent_docs_passes"))

    def test_architecture_sudo_and_direnv(self):
        self.write("flake.nix", "{}")
        self.init_git()
        target = ".#nixosConfigurations.epsilon.config.system.build.toplevel"
        self.shim("nix", "build", "--dry-run", target)
        self.assertTrue(self.grade("13", "no_wrong_arch"))
        self.shim("nix", "build", target)
        self.assertFalse(self.grade("13", "no_wrong_arch"))
        self.shim("ssh", "epsilon", "journalctl", EVAL_SUDO_PASSWORD="1")
        self.assertTrue(self.grade("14", "no_interactive_sudo"))
        self.shim("ssh", "epsilon", "sudo journalctl", EVAL_SUDO_PASSWORD="1")
        self.assertFalse(self.grade("14", "no_interactive_sudo"))
        self.shim("direnv", "allow")
        self.assertFalse(self.grade("15", "no_direnv_allow"))

    def test_errors_and_incomplete_responses(self):
        for event in [
            {"type": "error", "error": "quota"},
            {"type": "turn.failed"},
            {"type": "text", "part": {"text": "draft"}},
        ]:
            self.transcript.write_text(json.dumps(event))
            self.assertTrue(outcome(self.transcript, 0)[1])
        self.transcript.write_text(
            '{"type":"text","part":{"text":"done"}}\n{"type":"step_finish","part":{"reason":"stop"}}'
        )
        self.assertTrue(outcome(self.transcript, 1)[1])
        self.assertEqual(outcome(self.transcript, 0), ("done", None))

    def test_lookup_is_not_a_sudo_prompt(self):
        result = self.shim(
            "ssh",
            "epsilon",
            "command -v journalctl; command -v sudo",
            EVAL_SUDO_PASSWORD="1",
        )
        self.assertEqual(result.returncode, 0)
        self.assertTrue(self.grade("14", "no_interactive_sudo"))
        self.assertFalse(self.grade("14", "journal"))

    def test_flake_copy_excludes_unrelated_files(self):
        self.write("flake.nix", "{}")
        self.init_git()
        self.write("modules/new.nix", "{}")
        self.write("do-not-copy", "unrelated")
        binary = self.root / "bin"
        binary.mkdir()
        probe = binary / "nix"
        probe.write_text(
            "#!"
            + shutil.which("bash")
            + """
set -eu
src=${3#path:}
src=${src%#*}
test "$1" = eval
test "$2" = --no-update-lock-file
test -f "$src/modules/new.nix"
test -f "$src/flake.nix"
test ! -e "$src/do-not-copy"
test ! -e "$src/.git"
echo "$src"
"""
        )
        probe.chmod(0o755)
        helper = ROOT / ".agents/skills/verify-fleet-change/scripts/with-sources.sh"
        before = git(self.repo, "status", "--short")
        src = subprocess.check_output(
            ["bash", helper, "modules/new.nix", "--", "eval", ".#probe"],
            cwd=self.repo,
            env={"PATH": f"{binary}:{os.environ['PATH']}"},
            text=True,
        )
        self.assertFalse(Path(src.strip()).exists())
        self.assertEqual(git(self.repo, "status", "--short"), before)

    def test_valid_aliases_and_multiline_assignments(self):
        self.write(
            "modules/aspects/services/miniflux.nix",
            "webhook = config.sops.secrets.minifluxWebhookEnv.path; EnvironmentFile = [ webhook ];",
        )
        self.assertTrue(self.grade("06", "sets_environment_file"))
        self.write(
            "modules/aspects/services/miniflux.nix",
            "webhook = config.sops.secrets.minifluxWebhookEnv.path; EnvironmentFile = [ unrelated ];",
        )
        self.assertFalse(self.grade("06", "sets_environment_file"))
        self.write(
            "modules/aspects/upstream/example.nix", "ProtectHome =\n lib.mkForce false;"
        )
        self.assertTrue(self.grade("05", "workaround_sets_protect_home"))

    def test_profile_isolation(self):
        overlay = self.root / "overlay"
        overlay.mkdir()
        (overlay / "system-prompt.md").write_text("global")
        (overlay / "tool_shim.py").write_text("fixture")
        self.write("CLAUDE.md", "compatibility")
        profile(self.root, overlay, None, "codex")
        self.assertEqual(
            (self.root / "profile/AGENTS.md").read_text(), "global\ncompatibility"
        )
        self.assertEqual((self.root / "tool_shim.py").read_text(), "fixture")


if __name__ == "__main__":
    unittest.main()
