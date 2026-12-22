#!/usr/bin/env python3
"""Exercise publication against a real disposable Git remote and a fake GitHub API."""

import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "publisher", Path(__file__).with_name("upstream-publish.py")
)
publisher = importlib.util.module_from_spec(spec)
spec.loader.exec_module(publisher)


class Publication(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name) / "repo"
        self.remote = Path(self.temporary.name) / "remote.git"
        subprocess.run(
            ["git", "init", "--bare", "--quiet", str(self.remote)], check=True
        )
        self.root.mkdir()
        self.git("init", "--quiet", "-b", "main")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.invalid")
        self.git("config", "core.hooksPath", "/dev/null")
        module = self.root / "modules/aspects/upstream/fixture.nix"
        module.parent.mkdir(parents=True)
        module.write_text("keep\nworkaround\n")
        self.git("add", ".")
        self.git("commit", "--quiet", "-m", "base")
        self.git("remote", "add", "origin", str(self.remote))
        self.git("push", "--quiet", "origin", "main")
        self.prs = []
        self.closed = []
        self.automerges = []
        original = publisher.run

        def execute(*arguments, cwd=None, env=None):
            if arguments[0] != "gh":
                return original(*arguments, cwd=cwd or self.root, env=env)
            args = list(arguments[1:])
            if args[:2] == ["pr", "list"]:
                return json.dumps(
                    self.prs
                    if args[args.index("--state") + 1] == "open"
                    else self.closed
                )
            if args[:2] == ["pr", "create"]:
                sha = self.remote_tip()
                self.prs = [{"number": 42, "headRefOid": sha}]
                return "https://github.com/fixture/repo/pull/42"
            if args[:2] == ["pr", "merge"]:
                self.automerges.append(args)
                return ""
            raise AssertionError(arguments)

        self.addCleanup(patch.stopall)
        patch.object(publisher, "ROOT", self.root).start()
        patch.object(publisher, "run", execute).start()

    def git(self, *args):
        return subprocess.run(
            ["git", *args], cwd=self.root, check=True, capture_output=True, text=True
        ).stdout.strip()

    def remote_tip(self):
        return self.git(
            "ls-remote", "--heads", "origin", "automation/upstream-fixture"
        ).split()[0]

    def publish(self):
        return publisher.publish("fixture", "fixture/repo")

    def assert_cleanup(self, tip):
        self.assertEqual(
            self.git("diff", "--name-status", "HEAD", tip),
            "D\tmodules/aspects/upstream/fixture.nix",
        )

    def test_create_and_reuse_candidate(self):
        first = self.publish()
        self.assertEqual(first["pr"], 42)
        self.assert_cleanup(first["sha"])
        self.assertEqual(
            (self.root / "modules/aspects/upstream/fixture.nix").read_text(),
            "keep\nworkaround\n",
        )
        self.assertEqual(self.publish(), first)

    def test_recover_branch_before_pr_creation(self):
        first = self.publish()
        self.prs = []
        self.assertEqual(self.publish()["sha"], first["sha"])

    def test_publish_arms_automerge(self):
        first = self.publish()
        self.assertEqual(first["status"], "automerge-armed")
        self.assertEqual(
            self.automerges,
            [["pr", "merge", "42", "--repo", "fixture/repo", "--squash", "--auto"]],
        )
        # Re-arming an already-armed candidate stays a success.
        self.assertEqual(self.publish(), first)

    def test_stale_candidate_refreshes_onto_current_main(self):
        first = self.publish()
        (self.root / "modules/unrelated.nix").write_text("later\n")
        self.git("add", ".")
        self.git("commit", "--quiet", "-m", "main moved on")
        self.git("push", "--quiet", "origin", "main")
        second = self.publish()
        self.assertNotEqual(second["sha"], first["sha"])
        self.assertEqual(self.remote_tip(), second["sha"])
        self.assert_cleanup(second["sha"])
        self.assertEqual(self.prs[0]["number"], 42, "the open PR must be reused")
        self.assertEqual(len(self.automerges), 2)

    def test_stale_readiness_cannot_publish(self):
        self.git("commit", "--quiet", "--allow-empty", "-m", "main advanced")
        self.git("push", "--quiet", "origin", "main")
        self.git("checkout", "--quiet", "--detach", "HEAD^")
        with self.assertRaisesRegex(ValueError, "main advanced"):
            self.publish()
        self.assertEqual(
            self.git("ls-remote", "origin", "automation/upstream-fixture"), ""
        )
        self.assertEqual(self.automerges, [])

    def replace_candidate(self, *, stacked):
        first = self.publish()
        # Reintroduce the deleted file, either in the candidate or on top of it.
        parent = first["sha"] if stacked else "HEAD"
        tip = self.git("commit-tree", "HEAD^{tree}", "-p", parent, "-m", "human edit")
        self.git(
            "push",
            "--quiet",
            "origin",
            f"+{tip}:refs/heads/automation/upstream-fixture",
        )
        self.prs[0]["headRefOid"] = tip
        return tip

    def assert_candidate_untouched(self, tip):
        self.assertEqual(self.remote_tip(), tip)
        self.assertEqual(len(self.automerges), 1)

    def test_tampered_candidate_requires_review(self):
        tip = self.replace_candidate(stacked=False)
        with self.assertRaisesRegex(ValueError, "exact cleanup recipe"):
            self.publish()
        self.assert_candidate_untouched(tip)

    def test_stacked_commit_requires_review(self):
        tip = self.replace_candidate(stacked=True)
        with self.assertRaises(subprocess.CalledProcessError):
            self.publish()
        self.assert_candidate_untouched(tip)

    def test_stale_pr_head_requires_review(self):
        tip = self.publish()["sha"]
        self.prs[0]["headRefOid"] = self.git("rev-parse", "HEAD")
        with self.assertRaisesRegex(ValueError, "remote branch disagree"):
            self.publish()
        self.assert_candidate_untouched(tip)

    def test_conflicting_main_advance_fails_closed(self):
        first = self.publish()
        # Main changes the owned file, so the deletion matches neither the
        # new main nor the stale tip's parent reconstruction.
        (self.root / "modules/aspects/upstream/fixture.nix").write_text(
            "keep\nreworked\n"
        )
        self.git("add", ".")
        self.git("commit", "--quiet", "-m", "main moved on")
        self.git("push", "--quiet", "origin", "main")
        # The file changed on new main: the stale candidate
        # must be left alone for review, never force-updated.
        with self.assertRaises(ValueError):
            self.publish()
        self.assert_candidate_untouched(first["sha"])

    def test_closed_candidate_is_not_reopened(self):
        first = self.publish()
        self.prs = []
        self.closed = [{"number": 42}]
        with self.assertRaises(ValueError):
            self.publish()
        self.assertEqual(self.remote_tip(), first["sha"])

    def test_waiting_and_unavailable_never_publish(self):
        result, failed = publisher.sweep(
            {"fixture": {}}, {"fixture": "waiting-upstream"}, "fixture/repo"
        )
        self.assertFalse(failed)
        self.assertEqual(result["fixture"]["status"], "waiting-upstream")
        self.assertFalse(self.prs)
        result, failed = publisher.sweep({"fixture": {}}, {}, "fixture/repo")
        self.assertTrue(failed)
        self.assertFalse(self.prs)

    def test_closed_pr_with_deleted_branch_stays_deleted(self):
        self.publish()
        self.git("push", "--quiet", "origin", "--delete", "automation/upstream-fixture")
        self.prs = []
        self.closed = [{"number": 42}]
        with self.assertRaises(ValueError):
            self.publish()
        self.assertEqual(
            self.git("ls-remote", "--heads", "origin", "automation/upstream-fixture"),
            "",
        )

    def test_one_conflict_does_not_block_other_watchers(self):
        registry = {"broken": {}, "fixture": {}}
        result, failed = publisher.sweep(
            registry, {name: "PINNED-READY" for name in registry}, "fixture/repo"
        )
        self.assertTrue(failed)
        self.assertEqual(result["fixture"]["pr"], 42)
        self.assertEqual(
            result["broken"]["status"], "needs-attention (CalledProcessError)"
        )

    def test_invalid_watcher_cannot_touch_the_tree(self):
        with self.assertRaises(ValueError):
            publisher.publish("../fixture", "fixture/repo")
        self.assertFalse(self.prs)
        self.assertEqual(self.git("status", "--porcelain"), "")


if __name__ == "__main__":
    unittest.main()
