"""Exercise the lock workflow's shell step against a local Git remote."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

WORKFLOW_PATH = Path(sys.argv.pop(1))
WORKFLOW = WORKFLOW_PATH.read_text()
UPDATE = WORKFLOW.split("        run: |\n", 1)[1]
SCRIPT = "\n".join(line.removeprefix("          ") for line in UPDATE.splitlines())


def lock_fixture(revision, *, helium="old"):
    return json.dumps(
        {
            "root": "root",
            "nodes": {
                "root": {
                    "inputs": {
                        "nixpkgs": "nixpkgs_3",
                        "home-manager": "home-manager_2",
                        "helium-nix": "helium-nix",
                    }
                },
                "nixpkgs_3": {"locked": {"rev": revision}},
                "home-manager_2": {"locked": {"rev": "home-manager"}},
                "helium-nix": {"locked": {"rev": helium}},
            },
        }
    )


class LockUpdate(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.remote = self.root / "remote.git"
        self.checkout = self.root / "checkout"
        self.git("init", "--bare", "--initial-branch=main", str(self.remote))
        self.git("clone", str(self.remote), str(self.checkout))
        self.git("config", "user.name", "fixture", cwd=self.checkout)
        self.git("config", "user.email", "fixture@example.test", cwd=self.checkout)
        (self.checkout / "flake.lock").write_text(lock_fixture("old"))
        self.git("add", ".", cwd=self.checkout)
        self.git("commit", "-m", "fixture", cwd=self.checkout)
        self.git("push", "origin", "main", cwd=self.checkout)
        self.main = self.git("rev-parse", "HEAD", cwd=self.checkout)
        self.bin = self.root / "bin"
        self.bin.mkdir()

        (self.root / "next.lock").write_text(lock_fixture("new"))
        nix = self.bin / "nix"
        nix.write_text(
            f"#!{shutil.which('bash')}\n"
            'if [ "$FIXTURE_CHANGE" = 1 ]; then cp "$FIXTURE_ROOT/next.lock" flake.lock; fi\n'
            'if [ "$FIXTURE_BRANCH_RACE" = 1 ]; then '
            'git --git-dir="$FIXTURE_REMOTE" update-ref refs/heads/automation/flake-lock "$FIXTURE_MAIN"; fi\n'
        )
        nix.chmod(0o755)

        gh = self.bin / "gh"
        gh.write_text(
            f"#!{sys.executable}\n"
            "import json, os, subprocess, sys\n"
            "from pathlib import Path\n"
            "remote = os.environ['FIXTURE_REMOTE']\n"
            "args = sys.argv[1:]\n"
            "if args[:2] != ['auth', 'setup-git']:\n"
            "    with Path(os.environ['FIXTURE_REQUESTS']).open('a') as log:\n"
            "        log.write(json.dumps(args) + '\\n')\n"
            "if args[:2] == ['pr', 'list']:\n"
            "    print(os.environ['FIXTURE_PR'])\n"
            "elif args[:2] == ['pr', 'create']:\n"
            "    if os.environ['FIXTURE_LATE_BRANCH_RACE'] == '1':\n"
            "        subprocess.run(['git', '--git-dir', remote, 'update-ref', "
            "'refs/heads/automation/flake-lock', os.environ['FIXTURE_MAIN']], check=True)\n"
            "    print('https://github.com/fixture/nix/pull/123')\n"
            "elif args and args[0] == 'api':\n"
            "    endpoint = next(arg for arg in args if arg.startswith('repos/'))\n"
            "    sha = None\n"
            "    try:\n"
            "        sha = subprocess.check_output(['git', '--git-dir', remote, 'rev-parse', 'automation/flake-lock'], text=True).strip()\n"
            "    except subprocess.CalledProcessError:\n"
            "        pass\n"
            "    if '/pulls/' in endpoint:\n"
            "        print(json.dumps({'state': 'open', 'head': {'repo': {'full_name': 'fixture/nix'}, 'ref': 'automation/flake-lock', 'sha': 'wrong' if os.environ['FIXTURE_WRONG_PR_HEAD'] == '1' else sha}, 'base': {'ref': 'main'}}))\n"
            "        sys.exit(0)\n"
            "    if 'event=pull_request' in args:\n"
            "        workflow = 'pr-title.yml' if 'pr-title.yml/runs' in endpoint else 'ci.yml'\n"
            "        run = 12 if workflow == 'pr-title.yml' else 11\n"
            "        conclusion = os.environ['FIXTURE_TITLE_CI'] if workflow == 'pr-title.yml' else os.environ['FIXTURE_PR_CI']\n"
            "        if conclusion == 'missing': print(''); sys.exit(0)\n"
            "        status = 'in_progress' if conclusion == 'pending' else 'completed'\n"
            "        print(json.dumps({'id': run, 'status': status, 'conclusion': None if conclusion == 'pending' else conclusion, 'head_sha': sha, 'head_branch': 'automation/flake-lock', 'event': 'pull_request', 'path': '.github/workflows/' + ('other.yml' if os.environ['FIXTURE_WRONG_RUN_PATH'] == '1' else workflow)}))\n"
            "        sys.exit(0)\n"
        )
        gh.chmod(0o755)

        sleep = self.bin / "sleep"
        sleep.write_text(f"#!{shutil.which('bash')}\nexit 0\n")
        sleep.chmod(0o755)

        real_git = shutil.which("git")
        git = self.bin / "git"
        git.write_text(
            f"#!{shutil.which('bash')}\n"
            "set -e\n"
            'if [ "$FIXTURE_PRE_MERGE_MAIN_RACE" = 1 ] && [ "$1" = push ] '
            '&& [[ " $* " == *"refs/heads/main"* ]] '
            '&& [ ! -e "$FIXTURE_ROOT/main-raced" ]; then\n'
            '  current=$($REAL_GIT --git-dir="$FIXTURE_REMOTE" rev-parse refs/heads/main)\n'
            '  tree=$($REAL_GIT --git-dir="$FIXTURE_REMOTE" rev-parse "$current^{tree}")\n'
            "  race=$(printf 'racing main\\n' | "
            "GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.test "
            "GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.test "
            '$REAL_GIT --git-dir="$FIXTURE_REMOTE" commit-tree "$tree" -p "$current")\n'
            '  $REAL_GIT --git-dir="$FIXTURE_REMOTE" update-ref refs/heads/main "$race" "$current"\n'
            '  touch "$FIXTURE_ROOT/main-raced"\n'
            "fi\n"
            'exec "$REAL_GIT" "$@"\n'
        )
        git.chmod(0o755)
        self.real_git = real_git

    def git(self, *arguments, cwd=None, env=None):
        result = subprocess.run(
            ["git", *arguments],
            cwd=cwd,
            text=True,
            capture_output=True,
            check=True,
            env=(os.environ | env) if env else None,
        )
        return result.stdout.strip()

    def update(
        self,
        *,
        change=True,
        event="workflow_dispatch",
        pr="",
        title_ci="success",
        branch_race=False,
        late_branch_race=False,
        pre_merge_main_race=False,
        wrong_pr_head=False,
        wrong_run_path=False,
        pr_ci="success",
        app_token="dummy-secret",
    ):
        env = os.environ | {
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "FIXTURE_CHANGE": str(int(change)),
            "FIXTURE_PR": pr,
            "FIXTURE_BRANCH_RACE": str(int(branch_race)),
            "FIXTURE_LATE_BRANCH_RACE": str(int(late_branch_race)),
            "FIXTURE_TITLE_CI": title_ci,
            "FIXTURE_PRE_MERGE_MAIN_RACE": str(int(pre_merge_main_race)),
            "FIXTURE_WRONG_PR_HEAD": str(int(wrong_pr_head)),
            "FIXTURE_WRONG_RUN_PATH": str(int(wrong_run_path)),
            "FIXTURE_PR_CI": pr_ci,
            "GH_AUTOMATION_APP_TOKEN": app_token,
            "REAL_GIT": self.real_git,
            "FIXTURE_REMOTE": str(self.remote),
            "FIXTURE_MAIN": self.main,
            "FIXTURE_REQUESTS": str(self.root / "requests"),
            "FIXTURE_ROOT": str(self.root),
            "GH_REPO": "fixture/nix",
            "GITHUB_EVENT_NAME": event,
            "LOCK_UPDATE_POLL_SECONDS": "0",
            "LOCK_UPDATE_POLL_ATTEMPTS": "3",
        }
        (self.root / "requests").write_text("")
        (self.root / "main-raced").unlink(missing_ok=True)
        result = subprocess.run(
            ["bash", "-c", SCRIPT],
            cwd=self.checkout,
            env=env,
            text=True,
            capture_output=True,
        )
        self.requests = [
            json.loads(line)
            for line in (self.root / "requests").read_text().splitlines()
        ]
        return result

    def main_sha(self):
        return self.git("--git-dir", str(self.remote), "rev-parse", "main")

    def branch_sha(self):
        return self.git(
            "--git-dir", str(self.remote), "rev-parse", "automation/flake-lock"
        )

    def deploy_sha(self):
        return self.git("--git-dir", str(self.remote), "rev-parse", "deploy")

    def promote_main(self, sha):
        ci = WORKFLOW_PATH.with_name("ci.yml").read_text()
        promote = ci.split("      - name: Promote validated main\n        run: |\n", 1)[
            1
        ]
        return subprocess.run(
            ["bash", "-e", "-c", promote],
            cwd=self.checkout,
            env=os.environ | {"GITHUB_SHA": sha},
            text=True,
            capture_output=True,
        )

    def assert_no_deploy(self):
        self.assertEqual(
            self.git("ls-remote", "origin", "refs/heads/deploy", cwd=self.checkout), ""
        )

    def test_late_main_run_cannot_regress_lock_promotion(self):
        self.assertEqual(self.promote_main(self.main).returncode, 0)
        self.assertEqual(self.main, self.deploy_sha())
        result = self.update()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.promote_main(self.main).returncode, 0)
        self.assertEqual(self.branch_sha(), self.deploy_sha())

    def test_only_current_main_can_bootstrap_and_retry(self):
        self.git("commit", "--allow-empty", "-m", "next", cwd=self.checkout)
        new = self.git("rev-parse", "HEAD", cwd=self.checkout)
        self.assertNotEqual(self.promote_main(new).returncode, 0)
        self.assert_no_deploy()
        self.git("push", "origin", "main", cwd=self.checkout)
        self.assertEqual(self.promote_main(self.main).returncode, 0)
        self.assert_no_deploy()
        for _ in range(2):
            result = self.promote_main(new)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(self.deploy_sha(), new)

    def test_newer_push_wins_during_bootstrap(self):
        self.git("commit", "--allow-empty", "-m", "newer", cwd=self.checkout)
        newer = self.git("rev-parse", "HEAD", cwd=self.checkout)
        hook = self.checkout / ".git/hooks/pre-push"
        hook.write_text(
            f"#!{shutil.which('bash')}\n"
            f"git push --no-verify origin {newer}:refs/heads/main {newer}:refs/heads/deploy\n"
        )
        hook.chmod(0o755)
        self.assertNotEqual(self.promote_main(self.main).returncode, 0)
        self.assertEqual(self.main_sha(), newer)
        self.assertEqual(self.deploy_sha(), newer)

    def test_unverified_descendant_is_not_proof_of_promotion(self):
        self.git("commit", "--allow-empty", "-m", "other", cwd=self.checkout)
        other = self.git("rev-parse", "HEAD", cwd=self.checkout)
        self.git("push", "origin", "HEAD:refs/heads/deploy", cwd=self.checkout)
        self.git("switch", "--detach", self.main, cwd=self.checkout)
        self.assertNotEqual(self.promote_main(self.main).returncode, 0)
        self.assertNotEqual(self.update().returncode, 0)
        self.assertEqual(self.main_sha(), self.main)
        self.assertEqual(self.deploy_sha(), other)

    def test_rejected_deploy_leaves_lock_candidate_retryable(self):
        hook = self.remote / "hooks/update"
        hook.write_text(f'#!{shutil.which("bash")}\n[ "$1" != refs/heads/deploy ]\n')
        hook.chmod(0o755)
        result = self.update()
        self.assertNotEqual(result.returncode, 0)
        candidate = self.branch_sha()
        self.assertEqual(self.main_sha(), self.main)
        self.assert_no_deploy()
        hook.unlink()
        self.git("switch", "main", cwd=self.checkout)
        result = self.update(pr="123")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.main_sha(), candidate)
        self.assertEqual(self.deploy_sha(), candidate)

    def test_creates_validates_and_fast_forwards_main_to_same_sha(self):
        result = self.update()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.git("--git-dir", str(self.remote), "show", "main:flake.lock"),
            lock_fixture("new"),
        )
        self.assertEqual(self.main_sha(), self.branch_sha())
        self.assertEqual(self.main_sha(), self.deploy_sha())
        self.assertFalse(
            any(r[:2] == ["workflow", "run"] for r in self.requests),
            "App-authored PR checks should run without redundant dispatches",
        )
        self.assertTrue(any(r[:2] == ["pr", "create"] for r in self.requests))
        self.assertFalse(any(r[:2] == ["pr", "merge"] for r in self.requests))

    def test_existing_pr_refreshes_without_duplicate_create(self):
        self.git(
            "push", "origin", "HEAD:refs/heads/automation/flake-lock", cwd=self.checkout
        )
        result = self.update(pr="123")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(any(r[:2] == ["pr", "create"] for r in self.requests))
        self.assertFalse(any(r[:2] == ["pr", "merge"] for r in self.requests))
        self.assertEqual(
            self.git("--git-dir", str(self.remote), "show", "main:flake.lock"),
            lock_fixture("new"),
        )
        self.assertEqual(self.main_sha(), self.branch_sha())

    def test_scheduled_browser_only_update_publishes(self):
        updated = lock_fixture("old", helium="new")
        (self.root / "next.lock").write_text(updated)
        result = self.update(event="schedule", pr="123")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.git("--git-dir", str(self.remote), "show", "main:flake.lock"),
            updated,
        )
        self.assertEqual(self.main_sha(), self.deploy_sha())

    def test_scheduled_nixpkgs_change_validates_and_publishes(self):
        self.git("push", "origin", "main:refs/heads/deploy", cwd=self.checkout)
        result = self.update(event="schedule")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.main_sha(), self.branch_sha())
        self.assertEqual(self.main_sha(), self.deploy_sha())
        self.assertNotEqual(self.main_sha(), self.main)

    def test_no_change_closes_obsolete_pr_without_merge(self):
        result = self.update(change=False, pr="123")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(any(r[:3] == ["pr", "close", "123"] for r in self.requests))
        self.assertEqual(self.main_sha(), self.main)

    def test_candidate_failure_does_not_merge(self):
        self.git("push", "origin", "main:refs/heads/deploy", cwd=self.checkout)
        result = self.update(pr_ci="failure")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("concluded failure", result.stderr)
        self.assertEqual(self.main_sha(), self.main)
        self.assertEqual(self.main, self.deploy_sha())

    def test_title_failure_does_not_publish_validated_lock(self):
        result = self.update(title_ci="failure")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.main_sha(), self.main)

    def test_branch_change_during_pr_creation_does_not_merge(self):
        result = self.update(late_branch_race=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Lock branch changed", result.stderr)
        self.assertEqual(self.main_sha(), self.main)

    def test_missing_pr_ci_prevents_merge(self):
        result = self.update(pr_ci="missing")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(
            "Timed out waiting for required PR workflow ci.yml", result.stderr
        )
        self.assertEqual(self.main_sha(), self.main)

    def test_main_race_after_final_check_rejects_atomic_merge(self):
        result = self.update(pre_merge_main_race=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue((self.root / "main-raced").exists())
        self.assertIn("Atomic lock fast-forward was rejected", result.stderr)

        self.assert_no_deploy()
        raced_main = self.main_sha()
        self.assertNotEqual(raced_main, self.main)
        self.assertEqual(
            self.git("--git-dir", str(self.remote), "show", "main:flake.lock"),
            lock_fixture("old"),
        )
        candidate = self.branch_sha()
        ancestry = subprocess.run(
            [
                "git",
                "--git-dir",
                str(self.remote),
                "merge-base",
                "--is-ancestor",
                candidate,
                raced_main,
            ]
        )
        self.assertNotEqual(ancestry.returncode, 0)
        self.assertFalse(
            any(
                r[:2] == ["workflow", "run"] and r[r.index("--ref") + 1] == "main"
                for r in self.requests
            )
        )

    def test_action_required_does_not_publish(self):
        result = self.update(pr_ci="action_required")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("requests manual approval", result.stderr)
        self.assertEqual(self.main_sha(), self.main)

    def test_stale_pr_cannot_merge(self):
        result = self.update(wrong_pr_head=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.main_sha(), self.main)

    def test_unexpected_workflow_cannot_merge(self):
        result = self.update(wrong_run_path=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.main_sha(), self.main)

    def test_missing_app_token_fails_closed_with_guidance(self):
        result = self.update(app_token="")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("GH_AUTOMATION_APP_TOKEN", result.stderr)
        self.assertEqual(self.main_sha(), self.main)

    def test_lock_publisher_shell_is_parseable(self):
        result = subprocess.run(
            ["bash", "-n"], input=SCRIPT, capture_output=True, text=True
        )
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()
