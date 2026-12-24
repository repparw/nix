"""Create a Nextcloud CalDAV VTODO item from the command line."""

import argparse
from datetime import datetime, timezone
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import uuid

USAGE = 'Usage: t "TASK SUMMARY" [DATETIME]'
DEFAULT_USERNAME = "ubritos@gmail.com"
HTTP_CONNECT_TIMEOUT_SECONDS = 10
HTTP_TIMEOUT_SECONDS = 30
FOLD_LIMIT_OCTETS = 75

LEADING_IN_PATTERN = re.compile(r"^in\s+")
NOON_MIDNIGHT_PATTERN = re.compile(r"(^|\s)(noon|midnight)($|\s)")
TIME_PATTERN = re.compile(
    r"[0-9]:[0-9]|[0-9]t[0-9]|^@"
    r"|(^|[^a-zA-Z])([ap]\.?m\.?|hours?|mins?|minutes?|secs?|seconds?)($|[^a-zA-Z])"
)


class TodoError(Exception):
    """User-facing error reported to stderr with a non-zero exit code."""


def normalize_date_input(raw_datetime: str) -> str:
    """Normalize natural-language due date inputs for GNU date -d."""
    date_input = raw_datetime.lower()
    # GNU date accepts relative offsets without the leading "in".
    date_input = LEADING_IN_PATTERN.sub("", date_input, count=1)

    def replace_clock(match: re.Match[str]) -> str:
        clock = "00:00" if match.group(2) == "midnight" else "12:00"
        return f"{match.group(1)}{clock}{match.group(3)}"

    return NOON_MIDNIGHT_PATTERN.sub(replace_clock, date_input, count=1)


def parse_due(raw_datetime: str) -> tuple[str | None, bool]:
    """Parse an optional due date string via GNU date and return (due_line, timed_due)."""
    trimmed = raw_datetime.strip()
    if not trimmed:
        return None, False

    date_input = normalize_date_input(trimmed)
    result = subprocess.run(
        ["date", "-d", date_input, "+%s"],
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        raise TodoError(f"Error: Invalid due date: {trimmed}")

    try:
        due_epoch = int(result.stdout.strip())
    except ValueError as exc:
        raise TodoError(f"Error: Invalid due date: {trimmed}") from exc

    if TIME_PATTERN.search(date_input):
        due_utc = datetime.fromtimestamp(due_epoch, tz=timezone.utc)
        return f"DUE:{due_utc.strftime('%Y%m%dT%H%M%SZ')}", True

    due_local = datetime.fromtimestamp(due_epoch)
    return f"DUE;VALUE=DATE:{due_local.strftime('%Y%m%d')}", False


def read_password(password_file: str) -> str:
    """Read the first line of the Nextcloud secret file, stripping trailing CR/LF."""
    try:
        with open(password_file, encoding="utf-8") as handle:
            first_line = handle.readline()
    except OSError as exc:
        raise TodoError(
            f"Error: Nextcloud secret file is unreadable at {password_file}"
        ) from exc

    password = first_line.removesuffix("\n").removesuffix("\r")
    if not password:
        raise TodoError(f"Error: Nextcloud secret file is empty at {password_file}")
    return password


def escape_ical_text(value: str) -> str:
    """Escape RFC 5545 TEXT property values."""
    value = value.replace("\\", "\\\\")
    value = value.replace(";", "\\;")
    value = value.replace(",", "\\,")
    value = value.replace("\r\n", "\\n")
    value = value.replace("\r", "\\n")
    value = value.replace("\n", "\\n")
    return value


def fold_ical_line(line: str, limit: int = FOLD_LIMIT_OCTETS) -> bytes:
    """Fold an iCalendar content line to RFC 5545 75-octet UTF-8 chunks."""
    out = bytearray()
    width = 0
    for ch in line:
        encoded = ch.encode("utf-8")
        size = len(encoded)
        if width + size > limit:
            out.extend(b"\r\n ")
            width = 1
        out.extend(encoded)
        width += size
    out.extend(b"\r\n")
    return bytes(out)


def build_vtodo(
    summary: str,
    due_line: str | None = None,
    timed_due: bool = False,
    *,
    task_uid: str | None = None,
    now: datetime | None = None,
) -> tuple[str, bytes]:
    """Build a folded RFC 5545 VCALENDAR/VTODO payload and return (uid, payload)."""
    uid = task_uid or str(uuid.uuid4())
    timestamp = (now or datetime.now(timezone.utc)).astimezone(timezone.utc)
    dtstamp = timestamp.strftime("%Y%m%dT%H%M%SZ")
    task_text = escape_ical_text(summary)

    ical_lines = [
        "BEGIN:VCALENDAR",
        "VERSION:2.0",
        "PRODID:-//repparw t//EN",
        "BEGIN:VTODO",
        f"UID:{uid}",
        f"DTSTAMP:{dtstamp}",
        f"CREATED:{dtstamp}",
        "STATUS:NEEDS-ACTION",
        "PERCENT-COMPLETE:0",
        f"SUMMARY:{task_text}",
    ]
    if due_line:
        ical_lines.append(due_line)
    if timed_due:
        ical_lines.extend(
            [
                "BEGIN:VALARM",
                "ACTION:DISPLAY",
                "TRIGGER;RELATED=END:PT0S",
                f"DESCRIPTION:{task_text}",
                "END:VALARM",
            ]
        )
    ical_lines.extend(
        [
            "END:VTODO",
            "END:VCALENDAR",
        ]
    )
    payload = b"".join(fold_ical_line(line) for line in ical_lines)
    return uid, payload


def sanitize_error_body(raw: bytes) -> str:
    """Sanitize up to 512 bytes of HTTP error body for single-line stderr output."""
    text = raw[:512].decode("utf-8", errors="replace")
    text = text.translate(str.maketrans("\r\n\t", "   "))
    text = "".join(ch for ch in text if ord(ch) >= 0x20 and ord(ch) != 0x7F)
    return text.strip()


def format_http_error(status: int, raw_body: bytes) -> str:
    """Format a non-2xx CalDAV error message with optional sanitized response body."""
    header = f"Error: Failed to create task (HTTP status: {status})."
    preview = sanitize_error_body(raw_body)
    if preview:
        return f"{header}\n{preview}"
    return header


def escape_curl_config(value: str) -> str:
    """Escape backslashes and double quotes for a curl --config quoted string."""
    return value.replace("\\", "\\\\").replace('"', '\\"')


def upload_vtodo(
    caldav_url: str,
    username: str,
    password: str,
    task_uid: str,
    payload: bytes,
    *,
    timeout: float | None = None,
    connect_timeout: float | None = None,
) -> None:
    """Upload a VTODO payload via curl HTTP PUT with If-None-Match: *."""
    url = f"{caldav_url.rstrip('/')}/{task_uid}.ics"
    effective_timeout = HTTP_TIMEOUT_SECONDS if timeout is None else timeout
    effective_connect_timeout = min(
        HTTP_CONNECT_TIMEOUT_SECONDS if connect_timeout is None else connect_timeout,
        effective_timeout,
    )
    curl_user = escape_curl_config(f"{username}:{password}")

    with tempfile.TemporaryDirectory() as tmp_dir:
        config_path = Path(tmp_dir) / "curl.cfg"
        response_path = Path(tmp_dir) / "response"
        config_path.write_text(f'user = "{curl_user}"\n', encoding="utf-8")

        try:
            result = subprocess.run(
                [
                    "curl",
                    "-sS",
                    "-o",
                    str(response_path),
                    "-w",
                    "%{http_code}",
                    "--connect-timeout",
                    f"{effective_connect_timeout:g}",
                    "--max-time",
                    f"{effective_timeout:g}",
                    "--config",
                    str(config_path),
                    "-X",
                    "PUT",
                    "-H",
                    "If-None-Match: *",
                    "-H",
                    "Content-Type: text/calendar; charset=utf-8",
                    "--data-binary",
                    "@-",
                    "--",
                    url,
                ],
                input=payload,
                capture_output=True,
                timeout=effective_timeout + 2,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise TodoError("Error: Failed to contact Nextcloud CalDAV") from exc

        if result.returncode != 0:
            raise TodoError("Error: Failed to contact Nextcloud CalDAV")

        try:
            status = int(result.stdout.decode("ascii", errors="replace").strip())
        except ValueError as exc:
            raise TodoError("Error: Failed to contact Nextcloud CalDAV") from exc

        if not (200 <= status < 300):
            try:
                with open(response_path, "rb") as handle:
                    body = handle.read(512)
            except OSError:
                body = b""
            raise TodoError(format_http_error(status, body))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--caldav-url", required=True)
    parser.add_argument("--username", default=DEFAULT_USERNAME)
    parser.add_argument("--password-file", required=True)
    parser.add_argument("task_args", nargs="*")
    args = parser.parse_args(argv)

    task_args = args.task_args
    task_summary = task_args[0].strip() if task_args else ""
    if len(task_args) < 1 or len(task_args) > 2 or not task_summary:
        print(USAGE, file=sys.stderr)
        return 1

    raw_datetime = task_args[1] if len(task_args) == 2 else ""

    try:
        due_line, timed_due = parse_due(raw_datetime)
        password = read_password(args.password_file)
        task_uid, payload = build_vtodo(task_summary, due_line, timed_due)
        upload_vtodo(args.caldav_url, args.username, password, task_uid, payload)
    except TodoError as exc:
        print(str(exc), file=sys.stderr)
        return 1

    print(f"Task created: {task_summary}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
