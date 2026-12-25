#!/usr/bin/env python3
import importlib.util
import unittest
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "readiness", Path(__file__).with_name("upstream-readiness.py")
)
watch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(watch)
LOCK = {
    "nodes": {
        "root": {"inputs": {"nixpkgs": "np", "home-manager": "hm"}},
        "np": {"locked": {"rev": "nix-pin"}},
        "hm": {"locked": {"rev": "hm-pin"}},
    }
}


class Readiness(unittest.TestCase):
    def test_ancestry_including_exact_pin_and_wrong_merge_base(self):
        for status, base, expected in [
            ("ahead", "fix", True),
            ("identical", "fix", True),
            ("behind", "fix", False),
            ("diverged", "fix", False),
            ("ahead", "other", False),
        ]:
            with (
                self.subTest(status=status, base=base),
                patch.object(
                    watch,
                    "api",
                    return_value={"status": status, "merge_base_commit": {"sha": base}},
                ),
            ):
                self.assertEqual(watch.contains("repo", "fix", "pin"), expected)

    def test_pull_request_must_be_merged_and_pinned(self):
        spec = {"input": "home-manager", "repo": "owner/project", "pr": 123}
        with patch.object(watch, "api", return_value={"merged": False}):
            self.assertEqual(watch.detect(spec, LOCK), "waiting-upstream")
        with (
            patch.object(
                watch, "api", return_value={"merged": True, "merge_commit_sha": "fix"}
            ),
            patch.object(watch, "contains", return_value=False) as contains,
        ):
            self.assertEqual(watch.detect(spec, LOCK), "merged-not-pinned")
            contains.assert_called_once_with("owner/project", "fix", "hm-pin")

    def test_package_checks_the_tag_selected_by_nixpkgs(self):
        spec = {
            "input": "nixpkgs",
            "repo": "owner/app",
            "package": "app",
            "commit": "fix",
        }
        with (
            patch.object(
                watch,
                "source",
                return_value='version = "1.0"; tag = "v${finalAttrs.version}";',
            ) as source,
            patch.object(watch, "contains", return_value=True) as contains,
        ):
            self.assertEqual(watch.detect(spec, LOCK), "PINNED-READY")
            source.assert_called_once_with(
                "NixOS/nixpkgs", "pkgs/by-name/ap/app/package.nix", "nix-pin"
            )
            contains.assert_called_once_with("owner/app", "fix", "v1.0")

    def test_unresolved_source_cannot_trigger_cleanup(self):
        with self.assertRaises(ValueError):
            watch.source_ref('version = "1.0"; tag = computedTag;')


if __name__ == "__main__":
    unittest.main()
