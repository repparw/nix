import re
import sys
from collections import Counter
from pathlib import Path
from subprocess import check_output

from ast_grep_py import SgRoot

LANGUAGES = {
    "nix": "nix",
    "py": "python",
    "sh": "bash",
    "bash": "bash",
    "js": "javascript",
    "mjs": "javascript",
    "cjs": "javascript",
    "ts": "typescript",
    "css": "css",
    "lua": "lua",
    "tf": "hcl",
    "tfvars": "hcl",
    "hcl": "hcl",
    "yaml": "yaml",
    "yml": "yaml",
}


def comments(blob, language):
    source = check_output(["git", "cat-file", "blob", blob]).decode()
    lines = source.split("\n")
    for node in SgRoot(source, language).root().find_all(kind="comment"):
        text = node.text().rstrip()
        line = node.range().start.line
        if line == 0 and lines[0].startswith("#!") and text.startswith("#!"):
            continue
        if language == "bash" and text.startswith("# shellcheck "):
            continue
        if language == "yaml" and re.fullmatch(
            r"\s*-?\s*uses:\s+\S+@[a-fA-F0-9]{40}\s+#\s*v?\d+(?:\.\d+)*(?:-[\w.]+)?\s*",
            lines[line],
        ):
            continue
        yield text, line + 1


def new_comments():
    args = ["git", "diff", "--cached", "--raw", "-z", "--no-renames", "--no-abbrev"]
    fields = iter(check_output(args).decode(errors="surrogateescape").split("\0"))
    existing = Counter()
    staged = []
    for header in fields:
        if not header:
            break
        old_mode, mode, old, new, _ = header.removeprefix(":").split()
        path = next(fields)
        language = LANGUAGES.get(Path(path).suffix[1:])
        if (
            not language
            or path == "flake.nix"
            or path.endswith((".sops.yaml", ".terraform.lock.hcl"))
        ):
            continue
        if old_mode.startswith("100"):
            existing.update(text for text, _ in comments(old, language))
        if mode.startswith("100"):
            staged.extend((text, path, line) for text, line in comments(new, language))

    for text, path, line in staged:
        if existing[text]:
            existing[text] -= 1
        else:
            yield f"{path}:{line}"


locations = list(new_comments())
if locations:
    print(*locations, sep="\n", file=sys.stderr)
    sys.exit("Remove new comments. Put rationale in the commit message or PR.")
