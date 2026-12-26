"""Check upgrade evidence using disposable generation links and synthetic metadata."""

import json
from pathlib import Path
import runpy
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

helper = runpy.run_path(sys.argv.pop(1))
receipt = helper["receipt"]
snapshot = helper["snapshot"]
env = {
    "INVOCATION_ID": "1" * 32,
    "MONITOR_INVOCATION_ID": "1" * 32,
    "MONITOR_UNIT": "nixos-upgrade.service",
    "MONITOR_SERVICE_RESULT": "success",
    "MONITOR_EXIT_CODE": "exited",
    "MONITOR_EXIT_STATUS": "0",
}


class SnapshotTest(unittest.TestCase):
    def test_package_versions(self):
        parse = helper["package_version"]
        store = "/nix/store/" + "a" * 32 + "-"
        self.assertEqual(parse("niri", [store + "niri-26.04/bin/niri"]), "26.04")
        self.assertEqual(parse("systemd", [store + "systemd-263"]), "263")
        self.assertEqual(
            parse(
                "heroic",
                [store + "heroic-2.22.4-bwrap", store + "heroic-2.22.4/bin/heroic"],
            ),
            "2.22.4",
        )
        self.assertIsNone(parse("nix", [store + "nix-2.35.6", store + "nix-2.36.0"]))
        self.assertIsNone(parse("mesa", [store + "mesa-26.3.2-rc1"]))
        self.assertIsNone(parse("nix", [store + "nix-2"]))

    def test_requires_commit_revision(self):
        with patch(
            "subprocess.check_output", return_value=b'{"configurationRevision":"dirty"}'
        ):
            with self.assertRaises(ValueError):
                helper["version"](Path("/unused"))

    def test_upgrade_requires_matching_systemd_success(self):
        current = {"host": "alpha", "profileRevision": "b" * 40}
        before = receipt("before", env, current, None)
        for field in env:
            if field.startswith("MONITOR_"):
                with self.subTest(field=field), self.assertRaises(ValueError):
                    receipt("success", {**env, field: "failed"}, current, before)
        with self.assertRaises(ValueError):
            receipt("success", env, dict(current, host="pi"), before)

    def test_boot_requires_staged_build(self):
        # Two different store paths can have the same configuration revision.
        info = {"configurationRevision": "b" * 40, "kernelVersion": "6.13.0"}
        with (
            TemporaryDirectory() as directory,
            patch("socket.gethostname", return_value="alpha"),
            patch("subprocess.check_output", return_value=json.dumps(info).encode()),
        ):
            root = Path(directory)
            staged, rebuilt = root / "staged", root / "rebuilt"
            staged.mkdir()
            rebuilt.mkdir()
            active = root / "run/current-system"
            booted = root / "run/booted-system"
            profile = root / "nix/var/nix/profiles/system"
            for link in (active, booted, profile):
                link.parent.mkdir(parents=True, exist_ok=True)
                link.symlink_to(rebuilt)
            other = snapshot(root)
            before = receipt("before", env, other, None)
            profile.unlink()
            profile.symlink_to(staged)
            prior = json.loads(
                json.dumps(receipt("success", env, snapshot(root), before))
            )
            self.assertEqual(prior["after"]["profilePath"], str(staged.resolve()))
            self.assertFalse(prior["after"]["profileActive"])
            for link in (active, booted):
                link.unlink()
                link.symlink_to(staged)
            current = snapshot(root)
            self.assertEqual(
                receipt("confirm-boot", {}, current, prior)["after"], current
            )

            legacy = dict(prior["after"])
            del legacy["profilePath"]
            for reason, observed, saved in (
                ("different build", other, prior),
                ("missing path", current, dict(prior, after=legacy)),
                ("different host", dict(current, host="other"), prior),
                ("not booted", dict(current, bootActive=False), prior),
                ("inactive profile", dict(current, profileActive=False), prior),
                ("different revision", dict(current, profileRevision="c" * 40), prior),
                (
                    "wrong target",
                    current,
                    dict(prior, after=dict(prior["after"], profileRevision="c" * 40)),
                ),
                ("failed upgrade", current, dict(prior, result="failed")),
            ):
                with self.subTest(reason=reason), self.assertRaises(ValueError):
                    receipt("confirm-boot", {}, observed, saved)


if __name__ == "__main__":
    unittest.main()
