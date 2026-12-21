"""Emit only complete lists for the latest NixOS release."""

import re
import sys
from lxml import html

RELEASE = re.compile(r'<h2\b[^>]*\bid="sec-release-(\d{2}\.\d{2})"[^>]*>')
SECTIONS = (
    ("new modules", "new-modules"),
    ("breaking changes", "incompatibilities"),
    ("other notable changes", "notable-changes"),
)


def extract(body: str) -> str:
    release = RELEASE.search(body)
    if not release or '<h3 id="sec-release-' in body[: release.start()]:
        raise ValueError("Could not find NixOS release section")
    version = release[1]
    content = body[release.end() :].split("<h2", 1)[0]
    lines = [f"NixOS {version} release notes"]
    for label, suffix in SECTIONS:
        marker = f'id="sec-release-{version}-{suffix}"'
        blocks = [
            part for part in content.split("<h3")[1:] if marker in part.split(">", 1)[0]
        ]
        if len(blocks) != 1:
            raise ValueError(f"Missing or ambiguous {label} section")
        fragment = "<h3" + blocks[0]
        # HTML parsers silently repair a truncated response. Check boundaries first.
        for tag in ("h3", "ul", "li", "p"):
            count = len(re.findall(rf"<{tag}\b", fragment))
            if not count or count != fragment.count(f"</{tag}>"):
                raise ValueError(f"Incomplete {label} list")
        tree = html.fragment_fromstring(fragment, create_parent=True)
        items = tree.xpath(".//ul[not(ancestor::li)]/li")
        if not items:
            raise ValueError(f"Empty {label} list")
        lines.append(f"[{label}]")
        for item in items:
            for link in item.xpath(".//a[@href]"):
                link.text = f"[{link.text_content()}]({link.get('href')})"
                del link[:]
            value = " ".join(item.text_content().split())
            if not value or not item.xpath("./p"):
                raise ValueError(f"Malformed {label} item")
            lines.append(f"- {value}")
    return "\n".join(lines)


if __name__ == "__main__":
    try:
        print(extract(sys.stdin.read()))
    except ValueError as error:
        sys.exit(f"extract-nixos-release: {error}")
