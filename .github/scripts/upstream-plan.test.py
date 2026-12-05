#!/usr/bin/env python3
"""Focused tests for lock candidate atomic plan and fail-closed cleanup."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import upstream_cleanup

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("upstream_plan", ROOT / ".github/scripts/upstream-plan.py")
planner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(planner)


def lock(pin):
    return {"nodes": {"root": {"inputs": {"nixpkgs": "n", "home-manager": "h"}},
                      "n": {"locked": {"rev": pin}},
                      "h": {"locked": {"rev": "home-manager-pin"}}}}


APPLY_WATCHER = "example-package"
APPLY_PROBE = "nixosConfigurations.example.pkgs.example-package"
APPLY_SPEC = {"mode": "post-lock", "input": "nixpkgs",
              "coupling": "apply", "probe": APPLY_PROBE}


class PlanTests(unittest.TestCase):
    def setUp(self):
        self.registry = json.loads((ROOT / "modules/aspects/upstream/watchers.json").read_text())

    def evaluate(self, old="old", new="new", readiness=None, probe=None,
                 build_probe=True):
        readiness = readiness or (lambda name: "waiting-upstream")
        probe = probe or (lambda attribute: (True, ""))
        return planner.plan(lock(old), lock(new), self.registry,
                            readiness_fn=readiness, probe_fn=probe,
                            build_probe=build_probe)

    def test_normal_when_pin_unchanged(self):
        self.assertEqual(self.evaluate(old="old", new="old")["action"], "normal")

    def test_normal_when_no_cleanup_ready(self):
        self.assertEqual(self.evaluate()["action"], "normal")

    def test_legacy_atomic_watcher_is_rejected(self):
        self.registry["retired"] = {"mode": "atomic", "input": "nixpkgs"}
        with self.assertRaisesRegex(ValueError, "unsupported watcher mode"):
            self.evaluate()

    def test_apply_coupled_ready_diverts_the_lock(self):
        self.registry[APPLY_WATCHER] = APPLY_SPEC

        def readiness(name):
            return "PINNED-READY" if name == APPLY_WATCHER else "waiting-upstream"
        result = self.evaluate(readiness=readiness)
        self.assertEqual(result["action"], "atomic")
        self.assertTrue(result["automerge"])
        self.assertEqual(result["atomic"], [APPLY_WATCHER])

    def test_apply_coupled_unavailable_blocks_the_lock(self):
        self.registry[APPLY_WATCHER] = APPLY_SPEC
        result = self.evaluate(readiness=lambda name: "unavailable (CalledProcessError)")
        self.assertEqual(result["action"], "blocked")
        self.assertIn("unavailable", result["reason"])

    def test_apply_coupled_probe_failure_blocks_the_lock(self):
        self.registry[APPLY_WATCHER] = APPLY_SPEC
        # Not ready, but the pin moved and the workaround no longer applies:
        # publishing the lock would break the fleet's build.
        result = self.evaluate(probe=lambda attribute: (False, "patch does not apply"))
        self.assertEqual(result["action"], "blocked")
        self.assertIn("no longer applies", result["reason"])

    def test_apply_coupled_probe_pass_keeps_normal_publication(self):
        self.registry[APPLY_WATCHER] = APPLY_SPEC
        result = self.evaluate(probe=lambda attribute: (True, ""))
        self.assertEqual(result["action"], "normal")

    def test_pin_unchanged_never_probes(self):
        self.registry[APPLY_WATCHER] = APPLY_SPEC

        def explode(attribute):
            raise AssertionError("compatibility probe must run only when the pin moved")
        self.assertEqual(self.evaluate(old="old", new="old", probe=explode)["action"], "normal")

    def test_completed_apply_coupled_skips_probe_and_divert(self):
        self.registry[APPLY_WATCHER] = APPLY_SPEC
        result = self.evaluate(readiness=lambda name: "completed",
                               probe=lambda attribute: (False, "must not run"))
        self.assertEqual(result["action"], "normal")

    def test_apply_coupled_probe_runs_only_for_active_watchers(self):
        self.registry[APPLY_WATCHER] = APPLY_SPEC
        seen = []
        self.evaluate(probe=lambda attribute: (seen.append(attribute), (True, ""))[1])
        self.assertEqual(seen, [APPLY_PROBE])

    def test_apply_coupled_entries_declare_probes(self):
        apply_names = sorted(name for name, spec in self.registry.items()
                             if spec.get("coupling") == "apply")
        for name in apply_names:
            self.assertTrue(self.registry[name]["probe"], name)


    def test_unchanged_pin_skips_readiness(self):
        self.registry[APPLY_WATCHER] = APPLY_SPEC

        def explode(_):
            raise AssertionError("readiness must not run without a nixpkgs change")
        result = self.evaluate(old="new", new="new", readiness=explode)
        self.assertEqual(result["action"], "normal")

    def test_default_readiness_runs_once_for_active_watchers(self):
        self.registry[APPLY_WATCHER] = APPLY_SPEC
        selected = []
        def statuses(names):
            selected.append(names)
            return {name: "waiting-upstream" for name in names}
        with patch.object(planner, "_candidate_readiness", side_effect=statuses):
            planner.plan(lock("old"), lock("new"), self.registry,
                         probe_fn=lambda _: (True, ""))
        self.assertEqual(selected, [[APPLY_WATCHER]])

    def test_real_probe_constructs_nix_expression_and_preserves_patch_phase(self):
        self.registry[APPLY_WATCHER] = APPLY_SPEC

        class Done:
            returncode = 0
            stderr = ""
        with patch.object(planner.subprocess, "run", return_value=Done()) as run:
            ok, _ = planner.nix_build_ok(self.registry[APPLY_WATCHER]["probe"])
        self.assertTrue(ok)
        args = run.call_args.args[0]
        self.assertIn("--expr", args)
        self.assertIn("--impure", args)
        expression = args[args.index("--expr") + 1]
        self.assertIn(APPLY_PROBE, expression)
        self.assertIn("overrideAttrs", expression)
        self.assertNotIn("patchPhase =", expression)
        self.assertEqual(run.call_args.kwargs["env"]["UPSTREAM_WATCH_ROOT"],
                         str(planner.ROOT))

    @unittest.skipUnless(os.environ.get("NIX_PROBE_SMOKE") == "1",
                         "requires the CI Nix installer and flake inputs")
    def test_real_nix_probe_build_accepts_patch_without_compilation(self):
        fixture = ROOT / ".github/upstream/fixtures/probe"
        with patch.object(planner, "ROOT", fixture), patch.dict(
                os.environ, {"UPSTREAM_PROBE_REPO": str(ROOT)}):
            ok, detail = planner.nix_build_ok("valid")
        self.assertTrue(ok, detail)

    @unittest.skipUnless(os.environ.get("NIX_PROBE_SMOKE") == "1",
                         "requires the CI Nix installer and flake inputs")
    def test_real_nix_probe_build_rejects_incompatible_patch(self):
        fixture = ROOT / ".github/upstream/fixtures/probe"
        with patch.object(planner, "ROOT", fixture), patch.dict(
                os.environ, {"UPSTREAM_PROBE_REPO": str(ROOT)}):
            ok, detail = planner.nix_build_ok("incompatible")
        self.assertFalse(ok)
        self.assertIn("patch", detail.lower())

    @unittest.skipUnless(os.environ.get("NIX_PROBE_SMOKE") == "1",
                         "requires the CI Nix installer and flake inputs")
    def test_real_nix_probe_build_fails_without_the_workaround(self):
        fixture = ROOT / ".github/upstream/fixtures/probe"
        with patch.object(planner, "ROOT", fixture), patch.dict(
                os.environ, {"UPSTREAM_PROBE_REPO": str(ROOT)}):
            ok, detail = planner.nix_build_ok("absent")
        self.assertFalse(ok)
        self.assertIn("workaround", detail)

    @unittest.skipUnless(os.environ.get("NIX_PROBE_SMOKE") == "1",
                         "requires the CI Nix installer and flake inputs")
    def test_real_nix_evaluation_of_probe_attributes(self):
        # No package compilation: .drvPath forces evaluation of the exact
        # overridden derivation used by nix_build_ok for each fleet package.
        probes = {name: spec["probe"] for name, spec in self.registry.items()
                  if spec.get("coupling") == "apply"}
        for watcher, attribute in probes.items():
            with self.subTest(watcher=watcher):
                expression = f"({planner.nix_probe_expression(attribute)}).drvPath"
                result = subprocess.run(
                    ["nix", "eval", "--impure", "--raw", "--no-write-lock-file",
                     "--expr", expression],
                    env={**os.environ, "UPSTREAM_WATCH_ROOT": str(ROOT)},
                    capture_output=True, text=True, timeout=600,
                )
                self.assertEqual(result.returncode, 0, result.stderr[-1500:])
                self.assertTrue(result.stdout.strip().endswith(".drv"),
                                result.stdout)


    def test_registry_ids_match_readiness_detectors(self):
        spec = importlib.util.spec_from_file_location(
            "upstream_readiness", ROOT / ".github/scripts/upstream-readiness.py")
        readiness = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(readiness)
        declarative_prs = {k for k, v in self.registry.items() if "pr" in v and "repo" in v}
        expected = declarative_prs | {
            "wpaperd-fix",
            "moonshine-0-18",
            "t3code-0-1-13",
            "t3code-browser-libs",
            "tridactyl-reader",
            "fsr4-rdna2",
        }
        self.assertEqual(set(self.registry), expected)

    def test_registry_explicitly_limits_publication(self):
        self.assertFalse(any(v["mode"] == "atomic" for v in self.registry.values()))
        self.assertEqual(self.registry["nautilus-module"]["mode"], "notify-only")
        for name, spec in self.registry.items():
            if spec["mode"] == "post-lock":
                self.assertEqual(upstream_cleanup.module_path(name, spec),
                                 f"modules/aspects/upstream/{name}.nix")

    def test_registry_allows_retired_post_lock_watcher(self):
        self.registry = {
            name: self.registry[name] for name in ("nautilus-module", "wpaperd-fix")
        }
        with tempfile.TemporaryDirectory() as checkout, patch(f"{__name__}.ROOT", Path(checkout)):
            self.test_registry_explicitly_limits_publication()

    def test_bundle_coupled_ready_diverts_without_probe(self):
        self.registry["pure-pr"] = {
            "mode": "post-lock",
            "input": "nixpkgs",
            "repo": "NixOS/nixpkgs",
            "pr": 589125,
            "coupling": "bundle",
        }
        probed = []
        result = self.evaluate(
            readiness=lambda name: "PINNED-READY" if name == "pure-pr" else "waiting-upstream",
            probe=lambda attr: (probed.append(attr) or True, ""),
        )
        self.assertEqual(result["action"], "atomic")
        self.assertEqual(result["atomic"], ["pure-pr"])
        self.assertTrue(result["automerge"])

    def test_bundle_coupled_waiting_stays_normal_and_never_probes(self):
        self.registry = {
            "pure-pr": {
                "mode": "post-lock",
                "input": "nixpkgs",
                "repo": "NixOS/nixpkgs",
                "pr": 589125,
                "coupling": "bundle",
            }
        }
        probed = []
        result = self.evaluate(
            readiness=lambda name: "waiting-upstream",
            probe=lambda attr: (probed.append(attr) or False, "should not probe"),
        )
        self.assertEqual(result["action"], "normal")
        self.assertEqual(probed, [])

    def test_bundle_coupling_rejects_gated_or_incomplete_spec(self):
        self.registry["gated-bundle"] = {
            "mode": "post-lock",
            "input": "nixpkgs",
            "repo": "NixOS/nixpkgs",
            "pr": 589125,
            "validation": ["source"],
            "coupling": "bundle",
        }
        with self.assertRaisesRegex(ValueError, "ungated PR waits"):
            self.evaluate()

        self.registry["gated-bundle"] = {
            "mode": "post-lock",
            "input": "nixpkgs",
            "coupling": "bundle",
        }
        with self.assertRaisesRegex(ValueError, "declarative repo and pr"):
            self.evaluate()

    def test_tarball_nixpkgs_locks_detect_pin_movement(self):
        def tarball_lock(hex_hash):
            return {
                "root": "root",
                "nodes": {
                    "root": {"inputs": {"nixpkgs": "n", "home-manager": "h"}},
                    "n": {
                        "locked": {
                            "type": "tarball",
                            "url": f"https://releases.nixos.org/nixos/unstable/nixos-26.11pre100.{hex_hash}/nixexprs.tar.zst",
                        }
                    },
                    "h": {"locked": {"rev": "home-manager-pin"}},
                },
            }

        self.registry[APPLY_WATCHER] = APPLY_SPEC
        unchanged = planner.plan(
            tarball_lock("abcdef012345"),
            tarball_lock("abcdef012345"),
            self.registry,
            readiness_fn=lambda _: (_ for _ in ()).throw(AssertionError("should not check readiness")),
            probe_fn=lambda _: (_ for _ in ()).throw(AssertionError("should not probe")),
        )
        self.assertEqual(unchanged["action"], "normal")

        moved = planner.plan(
            tarball_lock("abcdef012345"),
            tarball_lock("123456fedcba"),
            self.registry,
            readiness_fn=lambda name: "PINNED-READY" if name == APPLY_WATCHER else "waiting-upstream",
            probe_fn=lambda _: (True, ""),
        )
        self.assertEqual(moved["action"], "atomic")
        self.assertEqual(moved["atomic"], [APPLY_WATCHER])


if __name__ == "__main__":
    unittest.main()
