#!/usr/bin/env python3
import importlib.util
import json
import subprocess
import tempfile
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
    def test_tridactyl_waits_for_the_selected_extension_release(self):
        lock = {
            "nodes": {
                "root": {"inputs": {"firefox-addons": "addons"}},
                "addons": {"locked": {"rev": "addon-pin"}},
            }
        }
        selected = {
            "revision": "addon-pin",
            "addons": [{"version": "1.25.1", "addonId": "tridactyl.vim@cmcaine.co.uk"}],
        }
        merged = {"merged": True, "merge_commit_sha": "fix"}
        with (
            patch.object(watch, "api", return_value={"merged": False}),
            patch.object(watch.subprocess, "run") as run,
        ):
            self.assertEqual(watch.detect("tridactyl-reader", lock), "waiting-upstream")
            run.assert_not_called()
        for included, expected in (
            (False, "merged-not-pinned"),
            (True, "PINNED-READY"),
        ):
            with (
                self.subTest(included=included),
                patch.object(watch, "api", return_value=merged),
                patch.object(
                    watch.subprocess,
                    "run",
                    return_value=subprocess.CompletedProcess(
                        [], 0, json.dumps(selected)
                    ),
                ),
                patch.object(watch, "contains", return_value=included) as contains,
            ):
                self.assertEqual(watch.detect("tridactyl-reader", lock), expected)
                contains.assert_called_once_with("tridactyl/tridactyl", "fix", "1.25.1")

    def test_tridactyl_rejects_wrong_pin_ambiguous_and_preview_metadata(self):
        lock = {
            "nodes": {
                "root": {"inputs": {"firefox-addons": "addons"}},
                "addons": {"locked": {"rev": "addon-pin"}},
            }
        }
        addon = {"version": "1.25.1", "addonId": "tridactyl.vim@cmcaine.co.uk"}
        for revision, addons in (
            ("wrong-pin", [addon]),
            ("addon-pin", []),
            ("addon-pin", [addon, addon]),
            ("addon-pin", [{**addon, "version": "1.26.0pre"}]),
            ("addon-pin", [{**addon, "addonId": "other"}]),
        ):
            selected = {"revision": revision, "addons": addons}
            with (
                self.subTest(selected=selected),
                patch.object(watch, "api", return_value={"merged": True}),
                patch.object(
                    watch.subprocess,
                    "run",
                    return_value=subprocess.CompletedProcess(
                        [], 0, json.dumps(selected)
                    ),
                ),
                patch.object(watch, "contains") as contains,
            ):
                self.assertEqual(
                    watch.inspect("tridactyl-reader", lock), "unavailable (ValueError)"
                )
                contains.assert_not_called()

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

    def test_upstream_unmerged_and_pin_behind(self):
        with patch.object(watch, "api", return_value={"merged": False}):
            self.assertEqual(watch.detect("tasks-org", LOCK), "waiting-upstream")
        with (
            patch.object(
                watch, "api", return_value={"merged": True, "merge_commit_sha": "fix"}
            ),
            patch.object(watch, "contains", return_value=False),
        ):
            self.assertEqual(watch.detect("tasks-org", LOCK), "merged-not-pinned")

    def test_glance_reddit_proxy_requires_pinned_source_ancestry(self):
        with patch.object(watch, "api", return_value={"merged": False}) as api:
            self.assertEqual(
                watch.detect("glance-reddit-proxy", LOCK), "waiting-upstream"
            )
            api.assert_called_once_with("repos/glanceapp/glance/pulls/1142")
        for fixed, expected in ((False, "merged-not-pinned"), (True, "PINNED-READY")):
            with (
                self.subTest(fixed=fixed),
                patch.object(
                    watch,
                    "api",
                    return_value={"merged": True, "merge_commit_sha": "fix"},
                ),
                patch.object(
                    watch, "package_contains", return_value=fixed
                ) as package_contains,
            ):
                self.assertEqual(watch.detect("glance-reddit-proxy", LOCK), expected)
                package_contains.assert_called_once_with(
                    "glance", "glanceapp/glance", "fix", "nix-pin"
                )

    def test_packages_require_source_ancestry_not_release_date(self):
        with (
            patch.object(
                watch,
                "source",
                return_value='version = "5.9.0"; tag = "release-${finalAttrs.version}";',
            ),
            patch.object(watch, "contains", return_value=False) as contains,
        ):
            self.assertFalse(
                watch.package_contains(
                    "qbittorrent", "qbittorrent/qBittorrent", "fix", "pin"
                )
            )
            contains.assert_called_once_with(
                "qbittorrent/qBittorrent", "fix", "release-5.9.0"
            )

    def test_version_tag_expression_is_resolved_exactly(self):
        self.assertEqual(
            watch.source_ref('version = "1.3.0"; tag = finalAttrs.version;'), "1.3.0"
        )

    def test_t3code_bump_is_a_plain_pr_wait(self):
        merged = {"merged": True, "merge_commit_sha": "merge-sha"}
        with patch.object(watch, "api", return_value={"merged": False}) as api:
            self.assertEqual(watch.detect("t3code-bump", LOCK), "waiting-upstream")
            api.assert_called_once_with("repos/NixOS/nixpkgs/pulls/589125")
        for included, expected in (
            (False, "merged-not-pinned"),
            (True, "PINNED-READY"),
        ):
            with (
                self.subTest(included=included),
                patch.object(watch, "api", return_value=merged),
                patch.object(watch, "contains", return_value=included) as contains,
                patch.object(watch, "source") as source,
            ):
                self.assertEqual(watch.detect("t3code-bump", LOCK), expected)
                contains.assert_called_once_with(
                    "NixOS/nixpkgs", "merge-sha", "nix-pin"
                )
                source.assert_not_called()

    def test_t3code_mcp_integration_is_a_plain_pr_wait(self):
        merged = {"merged": True, "merge_commit_sha": "merge-sha"}
        with patch.object(watch, "api", return_value={"merged": False}) as api:
            self.assertEqual(
                watch.detect("t3code-mcp-integration", LOCK), "waiting-upstream"
            )
            api.assert_called_once_with("repos/nix-community/home-manager/pulls/10312")
        for included, expected in (
            (False, "merged-not-pinned"),
            (True, "PINNED-READY"),
        ):
            with (
                self.subTest(included=included),
                patch.object(watch, "api", return_value=merged),
                patch.object(watch, "contains", return_value=included) as contains,
                patch.object(watch, "source") as source,
            ):
                self.assertEqual(watch.detect("t3code-mcp-integration", LOCK), expected)
                contains.assert_called_once_with(
                    "nix-community/home-manager", "merge-sha", "hm-pin"
                )
                source.assert_not_called()

    def test_completed_reads_checked_out_tree(self):
        with (
            tempfile.TemporaryDirectory() as directory,
            patch.object(watch, "ROOT", Path(directory)),
            patch.object(watch, "detect") as detect,
        ):
            self.assertEqual(watch.inspect("tasks-org", LOCK), "completed")
            detect.assert_not_called()

    def test_post_lock_workarounds_have_one_removable_file(self):
        root = Path(__file__).resolve().parents[2]
        registry = json.loads(
            (root / "modules/aspects/upstream/watchers.json").read_text()
        )
        for name, spec in registry.items():
            if spec["mode"] != "post-lock":
                continue
            with self.subTest(watcher=name):
                relative = f"modules/aspects/upstream/{name}.nix"
                self.assertEqual(watch.WORKAROUNDS[name][0], relative)
                self.assertNotIn("cleanup", spec)
                if not (root / relative).exists():
                    self.assertEqual(watch.inspect(name, LOCK), "completed")

    def test_tarball_nixpkgs_lock_resolves_rev(self):
        pinned_rev = "c" * 40
        tarball_lock = {
            "root": "root",
            "nodes": {
                "root": {"inputs": {"nixpkgs": "np"}},
                "np": {
                    "locked": {
                        "type": "tarball",
                        "rev": pinned_rev,
                        "url": "https://releases.nixos.org/nixos/unstable/nixos-26.11pre987654.cccccccccccc/nixexprs.tar.zst",
                    },
                    "original": {
                        "type": "tarball",
                        "url": "https://channels.nixos.org/nixos-unstable/nixexprs.tar.zst",
                    },
                },
            },
        }
        self.assertEqual(watch.pin(tarball_lock, "nixpkgs"), pinned_rev)


if __name__ == "__main__":
    unittest.main()
