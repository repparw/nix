"""Unit tests for the Nextcloud CalDAV todo client."""

import base64
from contextlib import redirect_stderr, redirect_stdout
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, HTTPServer
import importlib.util
import io
import os
from pathlib import Path
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch
import urllib.error

script_path = (
    sys.argv.pop(1)
    if len(sys.argv) > 1 and not sys.argv[1].startswith("-")
    else str(Path(__file__).with_name("todo.py"))
)
spec = importlib.util.spec_from_file_location("todo", script_path)
todo = importlib.util.module_from_spec(spec)
spec.loader.exec_module(todo)


class _CaldavRecorder:
    def __init__(self, status: int = 201, body: bytes = b"") -> None:
        self.status = status
        self.body = body
        self.requests: list[dict[str, object]] = []


def _start_caldav_server(
    recorder: _CaldavRecorder,
) -> tuple[HTTPServer, str, threading.Thread]:
    class Handler(BaseHTTPRequestHandler):
        def do_PUT(self) -> None:  # noqa: N802
            length = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(length)
            recorder.requests.append(
                {
                    "path": self.path,
                    "headers": {k.lower(): v for k, v in self.headers.items()},
                    "body": body,
                }
            )
            self.send_response(recorder.status)
            self.send_header("Content-Length", str(len(recorder.body)))
            self.end_headers()
            if recorder.body:
                self.wfile.write(recorder.body)

        def log_message(self, format: str, *args: object) -> None:
            return

    server = HTTPServer(("127.0.0.1", 0), Handler)
    host, port = server.server_address
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return (
        server,
        f"http://{host}:{port}/remote.php/dav/calendars/user/personal",
        thread,
    )


class TodoUnitTests(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.secret_file = self.root / "rcloneNextcloud"
        self.secret_file.write_text("app-secret-pass\n", encoding="utf-8")

    def run_cli(self, *cli_args: str) -> tuple[int, str, str]:
        stdout = io.StringIO()
        stderr = io.StringIO()
        with redirect_stdout(stdout), redirect_stderr(stderr):
            code = todo.main(list(cli_args))
        return code, stdout.getvalue(), stderr.getvalue()

    def test_escape_ical_text(self) -> None:
        raw = "Fix \\path; buy milk, eggs\r\nline2\rline3\nline4"
        expected = r"Fix \\path\; buy milk\, eggs\nline2\nline3\nline4"
        self.assertEqual(todo.escape_ical_text(raw), expected)

    def test_fold_ical_line_ascii_boundary(self) -> None:
        exact_75 = "A" * 75
        self.assertEqual(todo.fold_ical_line(exact_75), (exact_75 + "\r\n").encode())

        over_75 = "A" * 76
        self.assertEqual(
            todo.fold_ical_line(over_75),
            ("A" * 75 + "\r\n A\r\n").encode(),
        )

    def test_fold_ical_line_multibyte_utf8(self) -> None:
        # "SUMMARY:" is 8 bytes; 66 ASCII bytes = 74 bytes before a 4-byte emoji.
        # Adding the 4-byte emoji would be 78 bytes (> 75), so it must fold BEFORE the emoji.
        prefix = "SUMMARY:" + ("a" * 66)
        emoji = "\U0001f680"  # 4 UTF-8 bytes
        cjk = "\u6f22"  # 3 UTF-8 bytes
        accented = "\u00e9"  # 2 UTF-8 bytes
        line = prefix + emoji + (cjk * 30) + (accented * 20)

        folded = todo.fold_ical_line(line)
        self.assertTrue(folded.endswith(b"\r\n"))

        chunks = folded[:-2].split(b"\r\n")
        self.assertGreater(len(chunks), 1)
        for index, chunk in enumerate(chunks):
            self.assertLessEqual(len(chunk), 75)
            # Every chunk must be valid UTF-8 on its own (no split code points).
            decoded = chunk.decode("utf-8")
            if index > 0:
                self.assertTrue(decoded.startswith(" "))

        # Unfolding must recover the exact original line.
        unfolded = folded[:-2].replace(b"\r\n ", b"").decode("utf-8")
        self.assertEqual(unfolded, line)
        # First chunk must stop at 74 bytes right before the 4-byte emoji.
        self.assertEqual(chunks[0], prefix.encode("utf-8"))
        self.assertTrue(chunks[1].startswith(b" " + emoji.encode("utf-8")))

    def test_parse_due_timed_and_all_day(self) -> None:
        due_line, timed = todo.parse_due("2026-05-01 14:30 UTC")
        self.assertTrue(timed)
        self.assertEqual(due_line, "DUE:20260501T143000Z")

        due_line, timed = todo.parse_due("2026-05-01")
        self.assertFalse(timed)
        self.assertEqual(due_line, "DUE;VALUE=DATE:20260501")

        due_line, timed = todo.parse_due("   ")
        self.assertFalse(timed)
        self.assertIsNone(due_line)

    def test_parse_due_in_noon_and_midnight(self) -> None:
        self.assertEqual(todo.normalize_date_input("IN 2 hours"), "2 hours")
        self.assertEqual(todo.normalize_date_input("tomorrow NOON"), "tomorrow 12:00")
        self.assertEqual(
            todo.normalize_date_input("2026-05-01 midnight UTC"),
            "2026-05-01 00:00 utc",
        )

        due_in, timed_in = todo.parse_due("in 2 hours")
        self.assertTrue(timed_in)
        self.assertRegex(due_in, r"^DUE:\d{8}T\d{6}Z$")

        due_noon, timed_noon = todo.parse_due("2026-05-01 noon UTC")
        self.assertTrue(timed_noon)
        self.assertEqual(due_noon, "DUE:20260501T120000Z")

        due_midnight, timed_midnight = todo.parse_due("2026-05-01 midnight UTC")
        self.assertTrue(timed_midnight)
        self.assertEqual(due_midnight, "DUE:20260501T000000Z")

    def test_parse_due_invalid_date(self) -> None:
        with self.assertRaisesRegex(
            todo.TodoError, r"Error: Invalid due date: not-a-real-date"
        ):
            todo.parse_due("not-a-real-date")

    def test_read_password_variants_and_errors(self) -> None:
        self.assertEqual(todo.read_password(str(self.secret_file)), "app-secret-pass")

        no_newline = self.root / "no_newline"
        no_newline.write_bytes(b"secret-without-newline")
        self.assertEqual(todo.read_password(str(no_newline)), "secret-without-newline")

        crlf = self.root / "crlf"
        crlf.write_bytes(b"secret-crlf\r\nsecond-line\n")
        self.assertEqual(todo.read_password(str(crlf)), "secret-crlf")

        empty = self.root / "empty"
        empty.write_text("\n", encoding="utf-8")
        with self.assertRaisesRegex(
            todo.TodoError, r"Error: Nextcloud secret file is empty at "
        ):
            todo.read_password(str(empty))

        missing = self.root / "does-not-exist"
        with self.assertRaisesRegex(
            todo.TodoError, r"Error: Nextcloud secret file is unreadable at "
        ):
            todo.read_password(str(missing))

        if os.getuid() != 0:
            unreadable = self.root / "unreadable"
            unreadable.write_text("hidden", encoding="utf-8")
            unreadable.chmod(0)
            self.addCleanup(unreadable.chmod, 0o600)
            with self.assertRaisesRegex(
                todo.TodoError, r"Error: Nextcloud secret file is unreadable at "
            ):
                todo.read_password(str(unreadable))

    def test_build_vtodo_timed_vs_all_day(self) -> None:
        fixed_now = datetime(2026, 4, 1, 10, 0, 0, tzinfo=timezone.utc)
        uid, timed_payload = todo.build_vtodo(
            "Call Bob, Alice; sync",
            "DUE:20260501T143000Z",
            True,
            task_uid="11111111-2222-4333-8444-555555555555",
            now=fixed_now,
        )
        self.assertEqual(uid, "11111111-2222-4333-8444-555555555555")
        decoded_timed = timed_payload.decode("utf-8")
        self.assertIn("SUMMARY:Call Bob\\, Alice\\; sync\r\n", decoded_timed)
        self.assertIn("DUE:20260501T143000Z\r\n", decoded_timed)
        self.assertIn("BEGIN:VALARM\r\n", decoded_timed)
        self.assertIn("TRIGGER;RELATED=END:PT0S\r\n", decoded_timed)
        self.assertIn("DESCRIPTION:Call Bob\\, Alice\\; sync\r\n", decoded_timed)

        _, allday_payload = todo.build_vtodo(
            "Buy milk",
            "DUE;VALUE=DATE:20260501",
            False,
            task_uid="11111111-2222-4333-8444-555555555556",
            now=fixed_now,
        )
        decoded_allday = allday_payload.decode("utf-8")
        self.assertIn("DUE;VALUE=DATE:20260501\r\n", decoded_allday)
        self.assertNotIn("BEGIN:VALARM", decoded_allday)

    def test_cli_usage_validation(self) -> None:
        for bad_args in (
            [],
            ["   "],
            ["task", "tomorrow", "extra"],
        ):
            code, stdout, stderr = self.run_cli(
                "--caldav-url",
                "http://127.0.0.1:1/list",
                "--password-file",
                str(self.secret_file),
                "--",
                *bad_args,
            )
            self.assertEqual(code, 1)
            self.assertEqual(stdout, "")
            self.assertEqual(stderr.strip(), todo.USAGE)

    def test_cli_end_to_end_timed_task_put(self) -> None:
        recorder = _CaldavRecorder(status=201)
        server, caldav_url, _ = _start_caldav_server(recorder)
        self.addCleanup(server.shutdown)
        self.addCleanup(server.server_close)

        code, stdout, stderr = self.run_cli(
            "--caldav-url",
            caldav_url,
            "--username",
            "alice@example.com",
            "--password-file",
            str(self.secret_file),
            "--",
            "  - buy milk  ",
            "2026-05-01 09:00 UTC",
        )
        self.assertEqual(code, 0, stderr)
        self.assertEqual(stdout, "Task created: - buy milk\n")
        self.assertEqual(stderr, "")
        self.assertEqual(len(recorder.requests), 1)

        req = recorder.requests[0]
        self.assertRegex(
            str(req["path"]),
            r"^/remote\.php/dav/calendars/user/personal/[0-9a-f-]{36}\.ics$",
        )
        headers = req["headers"]
        expected_auth = "Basic " + base64.b64encode(
            b"alice@example.com:app-secret-pass"
        ).decode("ascii")
        self.assertEqual(headers["authorization"], expected_auth)
        self.assertEqual(headers["if-none-match"], "*")
        self.assertEqual(headers["content-type"], "text/calendar; charset=utf-8")

        body = req["body"].decode("utf-8")
        self.assertIn("SUMMARY:- buy milk\r\n", body)
        self.assertIn("DUE:20260501T090000Z\r\n", body)
        self.assertIn("BEGIN:VALARM\r\n", body)

    def test_cli_non_2xx_response_sanitizes_body(self) -> None:
        recorder = _CaldavRecorder(
            status=412,
            body=b"  Precondition\r\n\tFailed\x00\x07!  ",
        )
        server, caldav_url, _ = _start_caldav_server(recorder)
        self.addCleanup(server.shutdown)
        self.addCleanup(server.server_close)

        code, stdout, stderr = self.run_cli(
            "--caldav-url",
            caldav_url,
            "--password-file",
            str(self.secret_file),
            "--",
            "Check server",
        )
        self.assertEqual(code, 1)
        self.assertEqual(stdout, "")
        self.assertEqual(
            stderr,
            "Error: Failed to create task (HTTP status: 412).\nPrecondition   Failed!\n",
        )

    def test_cli_non_2xx_empty_body(self) -> None:
        recorder = _CaldavRecorder(status=500, body=b"")
        server, caldav_url, _ = _start_caldav_server(recorder)
        self.addCleanup(server.shutdown)
        self.addCleanup(server.server_close)

        code, stdout, stderr = self.run_cli(
            "--caldav-url",
            caldav_url,
            "--password-file",
            str(self.secret_file),
            "--",
            "Check server",
        )
        self.assertEqual(code, 1)
        self.assertEqual(stdout, "")
        self.assertEqual(
            stderr,
            "Error: Failed to create task (HTTP status: 500).\n",
        )

    def test_cli_network_error_and_timeout_argument(self) -> None:
        with patch.object(
            todo.urllib.request,
            "urlopen",
            side_effect=urllib.error.URLError("connection refused"),
        ) as mock_urlopen:
            code, stdout, stderr = self.run_cli(
                "--caldav-url",
                "https://example.invalid/dav",
                "--password-file",
                str(self.secret_file),
                "--",
                "Offline task",
            )

        self.assertEqual(code, 1)
        self.assertEqual(stdout, "")
        self.assertEqual(stderr, "Error: Failed to contact Nextcloud CalDAV\n")
        self.assertEqual(mock_urlopen.call_count, 1)
        _, kwargs = mock_urlopen.call_args
        self.assertEqual(kwargs["timeout"], 30)


if __name__ == "__main__":
    unittest.main()
