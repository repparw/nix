#!/usr/bin/env python3
"""Extract the latest NixOS release-notes lists from manual HTML on stdin.

Prints the release version followed by the new-module, breaking-change,
and notable-change items as plain text, one item per line. Exits nonzero
without printing a value when the release section is missing, so urlwatch
reports an ERROR instead of diffing a made-up value.
"""

import re
import sys

RELEASE_SECTION = re.compile(
    r'<h2[^>]*id="sec-release-\d{2}\.\d{2}"[^>]*>([\s\S]*?)(?=<h2[^>]*id="sec-release-|$)',
)
RELEASE_VERSION = re.compile(r'<h2[^>]*id="sec-release-(\d{2}\.\d{2})"[^>]*>')
SECTIONS = (
    ("new modules", "new-modules"),
    ("breaking changes", "incompatibilities"),
    ("other notable changes", "notable-changes"),
)
ITEM = re.compile(r'<li class="listitem"><p>([\s\S]*?)</p>(?:\s*</li>|</li>)')
LINK = re.compile(r"""<a\s+[^>]*href=["']([^"']+)["'][^>]*>([^<]+)</a>""")
TAG = re.compile(r"<[^>]+>")
WHITESPACE = re.compile(r"\s+")
ENTITIES = (
    ("&amp;", "&"),
    ("&lt;", "<"),
    ("&gt;", ">"),
    ("&quot;", '"'),
    ("&#39;", "'"),
    ("&#x201[cd];", '"'),
    ("&#x201[34];", "'"),
    ("&ndash;", "\u2013"),
    ("&mdash;", "\u2014"),
)


def clean_html(html: str) -> str:
    cleaned = LINK.sub(r"[\2](\1)", html)
    cleaned = TAG.sub("", cleaned)
    for entity, replacement in ENTITIES:
        cleaned = re.sub(entity, replacement, cleaned)
    return WHITESPACE.sub(" ", cleaned).strip()


def extract_items(section: re.Match[str] | None) -> list[str]:
    if section is None:
        return []
    return [clean_html(match.group(1)) for match in ITEM.finditer(section.group(1))]


def extract(body: str) -> str:
    release = RELEASE_SECTION.search(body)
    if release is None:
        raise ValueError("Could not find NixOS release section")
    version_match = RELEASE_VERSION.search(body)
    version = version_match.group(1) if version_match else "unknown"
    content = release.group(1)
    lines = [f"NixOS {version} release notes"]
    for label, suffix in SECTIONS:
        section = re.search(
            rf'<h3[^>]*id="sec-release-\d{{2}}\.\d{{2}}-{suffix}"[^>]*>([\s\S]*?)(?=<h3|$)',
            content,
        )
        lines.append(f"[{label}]")
        lines.extend(f"- {item}" for item in extract_items(section))
    return "\n".join(lines)


def main() -> int:
    try:
        print(extract(sys.stdin.read()))
    except ValueError as error:
        print(f"extract-nixos-release: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
