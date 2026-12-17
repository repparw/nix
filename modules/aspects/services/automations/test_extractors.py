#!/usr/bin/env python3
"""Tests for the urlwatch shellpipe extractors in this directory."""

import importlib.util
import subprocess
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent


def load(name: str):
    path = HERE / f"{name}.py"
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), path)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


eightbitdo = load("extract-8bitdo")
nixos_release = load("extract-nixos-release")


class EightBitdoTest(unittest.TestCase):
    def test_extracts_distant_firmware_entries(self):
        body = "".join(
            [
                '<section id="ultimate-2c-wireless">',
                "<!-- Controller firmware --><h5>Firmware v1.2.3</h5>",
                "x" * 6000,
                "<!-- Adapter firmware --><h5>Firmware v4.5.6</h5>",
            ]
        )
        self.assertEqual(eightbitdo.extract(body), ("1.2.3", "4.5.6"))

    def test_missing_section_fails_closed(self):
        with self.assertRaisesRegex(ValueError, "Could not find"):
            eightbitdo.extract('<div id="other">')

    def test_firmware_after_next_update_log_is_not_read(self):
        body = (
            '<div class="update-log" id="ultimate-2c-wireless">'
            "<!-- Controller firmware --><h5>Firmware v1</h5>"
            '<div class="update-log" id="other">'
            "<!-- Adapter firmware --><h5>Firmware v9</h5>"
        )
        with self.assertRaisesRegex(ValueError, "adapter"):
            eightbitdo.extract(body)

    def test_missing_or_invalid_controller_cannot_borrow_adapter_version(self):
        for version in ("", "<h5>Firmware vunknown</h5>"):
            with self.assertRaises(ValueError):
                eightbitdo.extract(
                    '<div id="ultimate-2c-wireless"><!-- Controller firmware -->'
                    + version
                    + "<!-- Adapter firmware --><h5>Firmware v4.5</h5>"
                )

    def test_cli_fails_closed_without_a_value(self):
        result = subprocess.run(
            [sys.executable, str(HERE / "extract-8bitdo.py")],
            input='<div id="other">',
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")
        self.assertIn("extract-8bitdo:", result.stderr)


class NixosReleaseTest(unittest.TestCase):
    BODY = """
    <h2 id="sec-release-25.11">NixOS 25.11</h2>
    <h3 id="sec-release-25.11-new-modules">New Modules</h3>
    <ul><li class="listitem"><p>Module <a href="https://example.org/foo">foo</a>
    added &amp; documented</p></li></ul>
    <h3 id="sec-release-25.11-incompatibilities">Breaking changes</h3>
    <ul><li class="listitem"><p>Option <code>bar</code> removed</p></li></ul>
    <h3 id="sec-release-25.11-notable-changes">Other notable changes</h3>
    <ul><li class="listitem"><p>Nested list</p><ul><li><p>Nested item</p></li></ul></li></ul>
    <h2 id="sec-release-25.05">NixOS 25.05</h2>
    <h3 id="sec-release-25.05-new-modules">New Modules</h3>
    <ul><li class="listitem"><p>Old module must not appear</p></li></ul>
    """

    def test_extracts_latest_release_lists(self):
        text = nixos_release.extract(self.BODY)
        lines = text.splitlines()
        self.assertEqual(lines[0], "NixOS 25.11 release notes")
        self.assertIn(
            "- Module [foo](https://example.org/foo) added & documented", lines
        )
        self.assertIn("- Option bar removed", lines)
        self.assertIn("[other notable changes]", lines)
        self.assertNotIn("Old module", text)

    def test_missing_release_section_fails_closed(self):
        with self.assertRaisesRegex(ValueError, "Could not find"):
            nixos_release.extract("<p>no release here</p>")

    def test_rejects_partial_release_without_emitting_a_value(self):
        for body in (
            self.BODY.split("<h3")[0],
            self.BODY.replace("25.11-incompatibilities", "25.05-incompatibilities"),
            self.BODY.replace("</li>", "", 1),
            self.BODY.split("Nested item")[0],
            self.BODY.replace("Option <code>bar</code> removed", ""),
        ):
            with self.subTest(body=body):
                result = subprocess.run(
                    [sys.executable, nixos_release.__file__],
                    input=body,
                    capture_output=True,
                    text=True,
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")

    def test_cli_prints_extracted_text(self):
        result = subprocess.run(
            [sys.executable, str(HERE / "extract-nixos-release.py")],
            input=self.BODY,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(result.stdout.startswith("NixOS 25.11 release notes"))


if __name__ == "__main__":
    unittest.main()
