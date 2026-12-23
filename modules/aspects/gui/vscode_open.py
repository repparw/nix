import os
import posixpath
import re
import shlex
import sys
from urllib.parse import unquote, urlsplit

MOSH = "@mosh@"
NVIM = "@nvim@"
TERMINAL_EXEC = "@terminalExec@"

if len(sys.argv) != 2:
    sys.exit("usage: vscode-open <vscode://...>")

u = urlsplit(sys.argv[1])
if u.scheme.lower() != "vscode":
    sys.exit(f"unsupported scheme: {u.scheme!r}")

if u.netloc.lower() == "file" and u.path:
    host, raw = None, u.path
elif u.netloc.lower() == "vscode-remote" and (
    m := re.fullmatch(r"/+ssh-remote\+([^/]+)/(.*)", u.path)
):
    host = unquote(m[1])
    if not host or host.startswith("-") or re.search(r"[\s\x00-\x1f\x7f]", host):
        sys.exit(f"invalid SSH target: {host!r}")
    raw = "/" + m[2]
else:
    sys.exit(f"unsupported vscode:// URI: {sys.argv[1]!r}")

path = re.sub(r"^/+", "/", "/" + unquote(raw))
if "\x00" in path:
    sys.exit("path must not contain NUL bytes")

pos = []
if m := re.match(r"^(.*?[^/]):(\d+)(?::(\d+))?$", path):
    path, line, col = m[1], m[2], m[3]
    pos = [f"+call cursor({line},{col})" if col else f"+{line}"]

path = path.rstrip("/") or "/"
d, f = posixpath.dirname(path) or "/", posixpath.basename(path)

if host:
    q = shlex.quote
    nvim = shlex.join(["nvim", *pos, "--", f])
    sh = (
        f"if [ -d {q(path)} ]; then cd -- {q(path)} && exec nvim .; "
        f"else cd -- {q(d)} && exec {nvim}; fi"
    )
    cmd = [TERMINAL_EXEC, "--", MOSH, "--", host, "sh", "-lc", sh]
else:
    wd, args = (path, ["."]) if os.path.isdir(path) else (d, [*pos, "--", f])
    cmd = [TERMINAL_EXEC, f"--dir={wd}", "--", NVIM, *args]

os.execv(cmd[0], cmd)
