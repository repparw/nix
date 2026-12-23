from dataclasses import dataclass
import os
import posixpath
import re
import shlex
import sys
from urllib.parse import unquote, urlsplit

MOSH = "@mosh@"
NVIM = "@nvim@"
TERMINAL_EXEC = "@terminalExec@"

SSH_REMOTE_PREFIX = "ssh-remote+"
LINE_COL_RE = re.compile(r"^(.+):(\d+):(\d+)$")
LINE_ONLY_RE = re.compile(r"^(.+):(\d+)$")


@dataclass(frozen=True)
class LocalTarget:
    path: str
    line: int | None = None
    col: int | None = None


@dataclass(frozen=True)
class RemoteTarget:
    host: str
    path: str
    line: int | None = None
    col: int | None = None


Target = LocalTarget | RemoteTarget


def _has_control_or_nul(value: str) -> bool:
    return any(ord(ch) < 32 or ord(ch) == 127 for ch in value)


def _split_line_col(path: str) -> tuple[str, int | None, int | None]:
    for pattern in (LINE_COL_RE, LINE_ONLY_RE):
        match = pattern.match(path)
        if match and not match.group(1).endswith("/"):
            base = match.group(1)
            line = int(match.group(2))
            col = int(match.group(3)) if len(match.groups()) == 3 else None
            return base, line, col
    return path, None, None


def _normalize_path(raw_path: str) -> tuple[str, int | None, int | None]:
    decoded = unquote(raw_path)
    if "\x00" in decoded:
        raise ValueError("path must not contain NUL bytes")
    if not decoded.startswith("/"):
        decoded = "/" + decoded
    decoded = re.sub(r"^/+", "/", decoded)
    path, line, col = _split_line_col(decoded)
    if path != "/":
        path = path.rstrip("/") or "/"
    return path, line, col


def parse_vscode_uri(uri: str) -> Target:
    parts = urlsplit(uri)
    if parts.scheme.lower() != "vscode":
        raise ValueError(f"unsupported URL scheme: {parts.scheme!r}")

    netloc = parts.netloc.lower()
    if netloc == "file":
        if not parts.path:
            raise ValueError("missing path in vscode://file URL")
        path, line, col = _normalize_path(parts.path)
        return LocalTarget(path=path, line=line, col=col)

    if netloc == "vscode-remote":
        stripped = parts.path.lstrip("/")
        authority, sep, raw_path = stripped.partition("/")
        if not authority.startswith(SSH_REMOTE_PREFIX):
            raise ValueError(f"unsupported remote authority: {authority!r}")
        if not sep:
            raise ValueError("missing path in vscode-remote URL")

        host = unquote(authority[len(SSH_REMOTE_PREFIX) :])
        if (
            not host
            or host.startswith("-")
            or _has_control_or_nul(host)
            or any(ch.isspace() for ch in host)
        ):
            raise ValueError(f"invalid SSH target: {host!r}")

        path, line, col = _normalize_path("/" + raw_path)
        return RemoteTarget(host=host, path=path, line=line, col=col)

    raise ValueError(f"unsupported vscode:// host: {parts.netloc!r}")


def _nvim_args(file_arg: str, line: int | None, col: int | None) -> list[str]:
    args: list[str] = []
    if line is not None:
        if col is not None:
            args.append(f"+call cursor({line},{col})")
        else:
            args.append(f"+{line}")
    args.extend(["--", file_arg])
    return args


def build_remote_shell_command(path: str, line: int | None, col: int | None) -> str:
    pos_args = ""
    if line is not None:
        cursor = f"+call cursor({line},{col})" if col is not None else f"+{line}"
        pos_args = f" {shlex.quote(cursor)}"
    return (
        f"p={shlex.quote(path)}; "
        'if [ -d "$p" ]; then cd -- "$p" && exec nvim .; '
        'else case "$p" in */*) d=${p%/*}; f=${p##*/} ;; *) d=.; f=$p ;; esac; '
        '[ -n "$d" ] || d=/; '
        f'cd -- "$d" && exec nvim{pos_args} -- "$f"; fi'
    )


def build_command(
    target: Target,
    *,
    mosh: str = MOSH,
    nvim: str = NVIM,
    terminal_exec: str = TERMINAL_EXEC,
    isdir=os.path.isdir,
) -> list[str]:
    if isinstance(target, RemoteTarget):
        remote_cmd = build_remote_shell_command(target.path, target.line, target.col)
        return [terminal_exec, "--", mosh, "--", target.host, "sh", "-lc", remote_cmd]

    if isdir(target.path):
        workdir, file_arg, line, col = target.path, ".", None, None
    else:
        workdir = posixpath.dirname(target.path) or "/"
        file_arg = posixpath.basename(target.path)
        line, col = target.line, target.col

    return [
        terminal_exec,
        f"--dir={workdir}",
        "--",
        nvim,
        *_nvim_args(file_arg, line, col),
    ]


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    dry_run = False
    if args and args[0] == "--dry-run":
        dry_run = True
        args = args[1:]

    if len(args) != 1:
        print("usage: vscode-open [--dry-run] <vscode://...>", file=sys.stderr)
        return 2

    try:
        target = parse_vscode_uri(args[0])
        command = build_command(target)
    except ValueError as exc:
        print(f"vscode-open: {exc}", file=sys.stderr)
        return 1

    if dry_run:
        print(shlex.join(command))
        return 0

    os.execv(command[0], command)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
