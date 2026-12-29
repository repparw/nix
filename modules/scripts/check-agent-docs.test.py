#!/usr/bin/env python3
"""Fixtures for check-agent-docs.py.

Runs the validator against temporary repositories that each carry one known
defect, then against a real repository root (passed as the first argument or
via AGENT_DOCS_ROOT) to prove the repaired tree passes.
"""

from __future__ import annotations

import importlib.util
import os
import sys
import tempfile
import unittest
from pathlib import Path

MODULE_PATH = Path(__file__).with_name("check-agent-docs.py")
_spec = importlib.util.spec_from_file_location("check_agent_docs", MODULE_PATH)
assert _spec and _spec.loader
check_agent_docs = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(check_agent_docs)

VALID_PAGE = """\
---
type: Runbook
title: Example
description: An example page.
when: Read when testing.
resource: README.md
tags: [test]
---

# Example
"""

VALID_SKILL = """\
---
name: example
description: Example agent skill.
---

# Example skill
"""


class ValidatorFixtures(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        (self.root / "README.md").touch()

    def write(self, rel: str, text: str):
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def test_valid_pages_and_skill_notes(self):
        self.write("docs/runbooks/example.md", VALID_PAGE)
        self.write(
            "docs/guide.md",
            '---\ntype: Agent Guide\ntitle: "Issue Tracker: GitHub"\n'
            "description: d\nwhen: w\ntags: [test]\n---\n",
        )
        self.write(".agents/skills/example/SKILL.md", VALID_SKILL)
        self.write(".agents/skills/example/notes.md", "# Notes\n")
        self.assertEqual([], check_agent_docs.validate_tree(self.root))

    def test_skill_metadata(self):
        for text, error in [
            ("# Example", "skill entrypoint is missing YAML frontmatter"),
            ("---\nname: [unclosed\n---\n", "not valid YAML"),
            (VALID_SKILL.replace("name: example\n", ""), "`name`"),
            (
                VALID_SKILL.replace("description: Example agent skill.", ""),
                "`description`",
            ),
        ]:
            with self.subTest(error=error):
                self.write(".agents/skills/example/SKILL.md", text)
                self.assertIn(
                    error, "\n".join(check_agent_docs.validate_tree(self.root))
                )

    def test_document_metadata(self):
        for text, error in [
            ("# Example", "missing YAML frontmatter"),
            (VALID_PAGE + "\x00", "NUL"),
            ("---\ntype: [unclosed\n---\n", "not valid YAML"),
            (VALID_PAGE.replace("when: Read when testing.", ""), "`when`"),
            (VALID_PAGE.replace("resource: README.md", ""), "`resource`"),
            (
                VALID_PAGE.replace("README.md", "nowhere.nix"),
                "does not exist: nowhere.nix",
            ),
            (VALID_PAGE.replace("Runbook", "Blog Post"), "unknown document type"),
        ]:
            with self.subTest(error=error):
                self.write("docs/example.md", text)
                self.assertIn(
                    error, "\n".join(check_agent_docs.validate_tree(self.root))
                )


class RepositoryFixture(unittest.TestCase):
    def test_repository_passes(self):
        root = os.environ.get("AGENT_DOCS_ROOT")
        if not root:
            self.skipTest("AGENT_DOCS_ROOT not set")
        errors = check_agent_docs.validate_tree(Path(root).resolve())
        self.assertEqual([], errors)


if __name__ == "__main__":
    if len(sys.argv) > 1:
        os.environ["AGENT_DOCS_ROOT"] = sys.argv[1]
    unittest.main(argv=[sys.argv[0]], verbosity=2)
