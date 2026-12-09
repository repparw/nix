#!/usr/bin/env python3
"""Extract 8BitDo Ultimate 2C firmware versions from page HTML on stdin.

Prints one line, ``controller vX, adapter vY``. Exits nonzero without
printing a value when either version cannot be found, so urlwatch reports
an ERROR instead of diffing a made-up value.
"""

import re
import sys

ANCHOR = 'id="ultimate-2c-wireless"'
NEXT_UPDATE_LOG = re.compile(
    r"""<div\b[^>]*\bclass=["'][^"']*\bupdate-log\b[^"']*["'][^>]*>""",
    re.IGNORECASE,
)
VERSION_PATTERNS = {
    "controller": re.compile(
        r"<!--\s*Controller firmware\s*-->[\s\S]*?<h5>\s*Firmware\s+v([^<\s]+)\s*</h5>",
        re.IGNORECASE,
    ),
    "adapter": re.compile(
        r"<!--\s*Adapter firmware\s*-->[\s\S]*?<h5>\s*Firmware\s+v([^<\s]+)\s*</h5>",
        re.IGNORECASE,
    ),
}


def extract(body: str) -> tuple[str, str]:
    start = body.find(ANCHOR)
    if start == -1:
        raise ValueError("Could not find Ultimate 2C Wireless update log section")
    section = body[start + len(ANCHOR) :]
    next_log = NEXT_UPDATE_LOG.search(section)
    if next_log is not None:
        section = section[: next_log.start()]
    versions = {}
    for label, pattern in VERSION_PATTERNS.items():
        match = pattern.search(section)
        if match is None:
            raise ValueError(f"Could not extract Ultimate 2C {label} firmware version")
        versions[label] = match.group(1).strip()
    return versions["controller"], versions["adapter"]


def main() -> int:
    try:
        controller, adapter = extract(sys.stdin.read())
    except ValueError as error:
        print(f"extract-8bitdo: {error}", file=sys.stderr)
        return 1
    print(f"controller v{controller}, adapter v{adapter}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
