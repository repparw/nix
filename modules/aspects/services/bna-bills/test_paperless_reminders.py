import importlib.util
import json
import os
import re
import shlex
import sqlite3
import subprocess
import tempfile
import textwrap
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
import sys
import unittest
import datetime as dt
import hashlib
from email.message import EmailMessage
from pathlib import Path

engine_path = Path(sys.argv.pop(1))


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


reminders = load("reminders", Path(__file__).with_name("paperless_reminders.py"))
engine = load("bna_bills", engine_path)
intake = load(
    "paperless_mail_intake", Path(__file__).with_name("paperless_mail_intake.py")
)


class ReminderTests(unittest.TestCase):
    def test_mastercard_email_and_review_paths(self):
        mail = EmailMessage()
        mail["From"] = "info@eresumen.com"
        mail["Subject"] = "Resumen Mastercard"
        mail.set_content(
            "Vencimiento: 01/12/26\nSaldo en Pesos: $ 13.240,00\nSaldo en Dólares: U$S 2,00"
        )
        mail.add_attachment(
            b"synthetic-pdf",
            maintype="application",
            subtype="pdf",
            filename="resumen.pdf",
        )

        class Mailbox:
            def uid(self, method, *args):
                if method == "SEARCH":
                    return "OK", [b"40 41"]
                self_uid, fields = args
                assert self_uid == b"41" and "BODY.PEEK[]" in fields
                return "OK", [
                    (
                        b'41 (X-GM-MSGID 255 INTERNALDATE "04-Dec-2026 01:00:00 +0000")',
                        mail.as_bytes(),
                    )
                ]

        now = dt.datetime(2026, 12, 4, 2, tzinfo=dt.timezone.utc)

        def match(slug, checksums):
            self.assertEqual(checksums, [hashlib.sha256(b"synthetic-pdf").hexdigest()])
            return 9, "readable"

        events = intake.collect(Mailbox(), 40, now, match)
        event = next(events)
        self.assertEqual(event["slug"], "bapro-mastercard")
        task, review = reminders.decide(engine, event)
        self.assertFalse(review)
        self.assertEqual(task["uid"], "bill-bapro-mastercard-2026-12@cf-bills")
        self.assertIn("13.240\\,00ars+2usd", task["ics"])

        events = intake.collect(Mailbox(), 40, now, lambda slug, checksums: (9, None))
        unreadable = next(events)
        task, review = reminders.decide(engine, unreadable)
        self.assertTrue(review)
        self.assertEqual(task["uid"], "bill-review-ff@epsilon")
        self.assertIn("DUE;VALUE=DATE:20261203", task["ics"])
        self.assertIn(
            "https://mail.google.com/mail/u/0/#all/ff", task["ics"].replace("\r\n ", "")
        )
        self.assertNotIn("13.240", task["ics"])
        self.assertEqual(
            list(
                intake.collect(
                    Mailbox(),
                    40,
                    now - dt.timedelta(minutes=45),
                    lambda slug, checksums: (9, None),
                )
            ),
            [],
        )

        unsupported, review = reminders.decide(
            engine, {**event, "text": "Unsupported layout"}
        )
        self.assertTrue(review)
        self.assertEqual(unsupported["uid"], "bill-review-ff@epsilon")

    def test_archive_only_acknowledged_imports(self):
        class Inbox:
            inbox = {"41", "42"}
            imported = {"41"}

            def uid(self, method, *args):
                if method == "SEARCH":
                    uid = args[2]
                    return "OK", [
                        uid.encode() if uid in self.inbox & self.imported else b""
                    ]
                uid, mutation, labels = args
                self.inbox.remove(uid)
                assert (mutation, labels) == ("-X-GM-LABELS", r"(\Inbox)")
                return "OK", []

        client = Inbox()
        cleared = set()
        for _ in range(2):
            intake.archive(
                client, [{"mail_uid": 41, "document_id": 9}], 40, cleared.add
            )
        self.assertEqual(client.inbox, {"42"})
        self.assertEqual(cleared, {9})

    def test_failed_archive_keeps_document_inbox(self):
        class Inbox:
            def uid(self, method, *args):
                if method == "SEARCH":
                    return "OK", [b"41"]
                assert method == "STORE"
                return "NO", []

        with self.assertRaisesRegex(RuntimeError, "archive failed"):
            intake.archive(Inbox(), [{"mail_uid": 41, "document_id": 9}], 40, self.fail)

    def test_bank_layouts(self):
        cases = [
            (
                "bna-mastercard",
                "Vencimiento actual: 25-Nov-26 Saldo Actual: $ 93.399,12 "
                "Pago Minimo: $ 10.340,00 SALDO ACTUAL 93.399,12 34,13",
                "20261125",
            ),
            (
                "bna-visa",
                "VENCIMIENTO SALDO $ 01 Dec 26 20.336,36 "
                "SUC: 123 SALDO U$S 23,52 PAGO MIN. $ 800,00",
                "20261201",
            ),
            (
                "bapro-visa",
                "VENCIMIENTO SALDO $ SALDO U$S PAGO MIN.$ PAGO MIN.U$S\n"
                "01 Dic 26 191.291,52 79,95 81.780,00 -,--",
                "20261201",
            ),
        ]
        for slug, statement, due in cases:
            with self.subTest(slug=slug):
                result = reminders.reminder_from_statement(engine, slug, statement)
                self.assertIn(f"DUE;VALUE=DATE:{due}", result["ics"])
                self.assertEqual(
                    result["uid"],
                    engine.build_uid(
                        slug,
                        f"{due[:4]}-{due[4:6]}-{due[6:]}",
                    ),
                )
                with self.assertRaises(ValueError):
                    reminders.reminder_from_statement(engine, slug, "")

    def test_watermark_and_read_only_selection(self):
        class Mailbox:
            capabilities = ("X-GM-EXT-1",)

            def select(self, folder, *, readonly):
                self.selection = (folder, readonly)
                return "OK", []

            def response(self, key):
                return key, [b"17"]

            def uid(self, method, *args):
                raise AssertionError(
                    "A stale acknowledgement must not reach the mailbox"
                )

        client = Mailbox()
        intake.open_inbox(client, 17, readonly=True)
        self.assertEqual(client.selection, (intake.ALL_MAIL, True))
        with self.assertRaisesRegex(RuntimeError, "UIDVALIDITY changed"):
            intake.open_inbox(client, 18, readonly=False)
        with self.assertRaisesRegex(ValueError, "watermark"):
            intake.archive(client, [{"mail_uid": 40, "document_id": 9}], 40, self.fail)


class DeliveryTests(unittest.TestCase):
    def setUp(self):
        self.tasks = {}
        self.calls = []
        self.unavailable = False
        self.fail_after_create = False
        fixture = self

        class Calendar(BaseHTTPRequestHandler):
            def do_HEAD(self):
                fixture.calls.append(self.path)
                self.send_response(
                    503
                    if fixture.unavailable
                    else 200
                    if self.path in fixture.tasks
                    else 404
                )
                self.end_headers()

            def do_PUT(self):
                fixture.calls.append(self.path)
                body = self.rfile.read(int(self.headers["Content-Length"]))
                if fixture.unavailable:
                    self.send_response(503)
                elif self.headers.get("If-None-Match") != "*":
                    self.send_response(400)
                elif self.path in fixture.tasks:
                    self.send_response(412)
                else:
                    fixture.tasks[self.path] = body
                    self.send_response(503 if fixture.fail_after_create else 201)
                self.end_headers()

            def log_message(self, *_):
                pass

        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.ledger = Path(directory.name) / "ledger.sqlite3"
        server = HTTPServer(("127.0.0.1", 0), Calendar)
        self.addCleanup(server.server_close)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.shutdown)
        self.url = f"http://127.0.0.1:{server.server_port}"

    def run_cli(self, event, *, write=True, success=True):
        command = [
            sys.executable,
            reminders.__file__,
            str(engine_path),
            "--ledger",
            str(self.ledger),
            "--archive-ready",
        ]
        env = {}
        if write:
            command.append("--write")
            env = {
                "NEXTCLOUD_CALDAV_URL": self.url,
                "NEXTCLOUD_USER": "fixture",
                "NEXTCLOUD_APP_PASSWORD": "fixture",
            }
        result = subprocess.run(
            command,
            env=env,
            input=json.dumps([event]),
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertEqual(result.returncode, 0 if success else 1, result.stderr)
        if not success:
            self.assertIn(event["id"], result.stderr)
        return json.loads(result.stdout)

    def test_review_retries_through_cli(self):
        def deliver(reason, message="ff", success=True):
            event = {
                "id": f"mail-{message}",
                "received_date": "2026-12-03",
                "reason": reason,
                "mail_uid": 41,
                "document_id": 9,
            }
            self.assertEqual(self.run_cli(event, success=success), [])

        deliver("import-not-completed")
        key = "/bill-review-ff%40epsilon.ics"
        self.assertEqual(list(self.tasks), [key])
        self.assertIn(b"DUE;VALUE=DATE:20261203", self.tasks[key])
        self.assertIn(b"Paperless import did not complete", self.tasks[key])
        completed = self.tasks[key].replace(b"NEEDS-ACTION", b"COMPLETED")
        self.tasks[key] = completed
        self.calls.clear()
        deliver("unreadable-import")
        self.assertEqual(self.calls, [])
        self.ledger.unlink()
        deliver("missing-pdf")
        self.assertEqual(self.tasks, {key: completed})

        legacy = "/bill-review-ab-missing-pdf%40epsilon.ics"
        self.tasks[legacy] = b"STATUS:COMPLETED"
        deliver("unreadable-import", "ab")
        self.assertEqual(self.tasks, {key: completed, legacy: b"STATUS:COMPLETED"})
        self.unavailable = True
        deliver("unreadable-import", "ac", success=False)
        self.assertEqual(len(self.tasks), 2)
        self.unavailable = False
        deliver("unreadable-import", "ac")
        self.assertEqual(len(self.tasks), 3)
        with sqlite3.connect(self.ledger) as db:
            db.execute(
                "INSERT INTO delivered VALUES (?)",
                ("bill-review-ad-missing-pdf@epsilon",),
            )
        db.close()
        self.calls.clear()
        deliver("unreadable-import", "ad")
        self.assertEqual(self.calls, [])

    def test_retry_after_calendar_saved_but_response_failed(self):
        event = {
            "id": "mail-ff",
            "received_date": "2026-12-03",
            "reason": "missing-pdf",
        }
        self.fail_after_create = True
        self.assertEqual(self.run_cli(event, success=False), [])
        self.assertEqual(len(self.tasks), 1)
        saved = self.tasks.copy()
        self.fail_after_create = False
        self.calls.clear()
        self.assertEqual(self.run_cli({**event, "reason": "unreadable-import"}), [])
        self.assertIn("/bill-review-ff%40epsilon.ics", self.calls)
        self.assertEqual(self.tasks, saved)
        self.calls.clear()
        self.assertEqual(self.run_cli(event), [])
        self.assertEqual(self.calls, [])

    def test_shadow_and_bill_replay_through_cli(self):
        event = {
            "id": "mail-ff",
            "mail_uid": 41,
            "document_id": 9,
            "slug": "bapro-mastercard",
            "received_date": "2026-12-03",
            "text": "Vencimiento: 14/12/26\nSaldo en Pesos: $ 12,34",
        }
        ready = [{"mail_uid": 41, "document_id": 9}]
        self.unavailable = True
        self.assertEqual(self.run_cli(event, write=False), [])
        self.assertFalse(self.ledger.exists())
        self.assertEqual(self.calls, [])
        self.assertEqual(self.run_cli(event, success=False), [])
        self.assertEqual(self.tasks, {})
        self.unavailable = False
        self.assertEqual(self.run_cli(event), ready)
        key = "/bill-bapro-mastercard-2026-12%40cf-bills.ics"
        completed = self.tasks[key].replace(b"NEEDS-ACTION", b"COMPLETED")
        self.assertIn(b"STATUS:COMPLETED", completed)
        self.tasks[key] = completed
        self.calls.clear()
        self.assertEqual(self.run_cli(event), ready)
        self.assertEqual(self.calls, [])
        self.ledger.unlink()
        self.assertEqual(self.run_cli(event), ready)
        self.assertEqual(self.calls, [key])
        self.assertEqual(self.tasks, {key: completed})


def load_deliver_wrapper():
    nix_path = Path(__file__).with_name("bna-bills.nix")
    if not nix_path.exists():
        nix_path = Path(__file__).resolve().parent.parent / "bna-bills.nix"
    source = nix_path.read_text()
    match = re.search(
        r"if mail\.deliver then\s+''\n(.*?)\n\s+''\s+else",
        source,
        re.DOTALL,
    )
    if match is None:
        raise AssertionError("Could not locate mail.deliver wrapper in bna-bills.nix")
    return textwrap.dedent(match.group(1)).replace("''$", "$")


class WrapperTests(unittest.TestCase):
    def setUp(self):
        self.tasks = {}
        fixture = self

        class Calendar(BaseHTTPRequestHandler):
            def do_PUT(self):
                body = self.rfile.read(int(self.headers["Content-Length"]))
                if self.headers.get("If-None-Match") != "*":
                    self.send_response(400)
                elif self.path in fixture.tasks:
                    self.send_response(412)
                else:
                    fixture.tasks[self.path] = body
                    self.send_response(201)
                self.end_headers()

            def log_message(self, *_):
                pass

        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.workdir = Path(directory.name)
        self.ledger = self.workdir / "ledger.sqlite3"
        server = HTTPServer(("127.0.0.1", 0), Calendar)
        self.addCleanup(server.server_close)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.shutdown)
        self.url = f"http://127.0.0.1:{server.server_port}"

    def run_wrapper(
        self,
        collect_body,
        *,
        archive_exit=0,
        process_cmd=None,
    ):
        calls_file = self.workdir / "calls.log"
        archived_file = self.workdir / "archived.json"
        if calls_file.exists():
            calls_file.unlink()
        if archived_file.exists():
            archived_file.unlink()

        if process_cmd is None:
            process_cmd = (
                f"{shlex.quote(sys.executable)} "
                f"{shlex.quote(reminders.__file__)} "
                f"{shlex.quote(str(engine_path))}"
            )
        wrapper_body = (
            load_deliver_wrapper()
            .replace("${process}", process_cmd)
            .replace(
                "/var/lib/paperless-bill-reminders/delivered.sqlite3",
                shlex.quote(str(self.ledger)),
            )
        )
        script = "\n".join(
            [
                "set -o errexit",
                "set -o nounset",
                "set -o pipefail",
                "intake() {",
                f"  printf '%s\\n' \"$1\" >> {shlex.quote(str(calls_file))}",
                '  if [[ "$1" == "collect" ]]; then',
                collect_body,
                '  elif [[ "$1" == "archive" ]]; then',
                f"    cat > {shlex.quote(str(archived_file))}",
                f"    return {archive_exit}",
                "  else",
                "    return 99",
                "  fi",
                "}",
                wrapper_body,
            ]
        )
        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "NEXTCLOUD_CALDAV_URL": self.url,
            "NEXTCLOUD_USER": "fixture",
            "NEXTCLOUD_APP_PASSWORD": "fixture",
        }
        result = subprocess.run(
            ["bash", "-c", script],
            env=env,
            capture_output=True,
            text=True,
            timeout=10,
        )
        calls = calls_file.read_text().splitlines() if calls_file.exists() else []
        archived = archived_file.read_text() if archived_file.exists() else None
        return result, calls, archived

    def test_skips_archive_on_empty_ready_payload(self):
        result, calls, archived = self.run_wrapper("printf '[]\\n'")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, ["collect"])
        self.assertIsNone(archived)

        result, calls, archived = self.run_wrapper(
            "printf '[]\\n'",
            process_cmd="bash -c 'cat >/dev/null; printf \" [ \\n ] \\n\"'",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, ["collect"])
        self.assertIsNone(archived)

    def test_archives_non_empty_ready_statements(self):
        event = {
            "id": "mail-ff",
            "mail_uid": 41,
            "document_id": 9,
            "slug": "bapro-mastercard",
            "received_date": "2026-12-03",
            "text": "Vencimiento: 14/12/26\nSaldo en Pesos: $ 12,34",
        }
        payload = shlex.quote(json.dumps([event]))
        result, calls, archived = self.run_wrapper(f"printf '%s\\n' {payload}")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, ["collect", "archive"])
        self.assertEqual(json.loads(archived), [{"mail_uid": 41, "document_id": 9}])
        self.assertIn(
            "mail-ff: bill-bapro-mastercard-2026-12@cf-bills created", result.stderr
        )

    def test_partial_delivery_failure_archives_ready_and_exits_nonzero(self):
        events = [
            {
                "id": "mail-ff",
                "mail_uid": 41,
                "document_id": 9,
                "slug": "bapro-mastercard",
                "received_date": "2026-12-03",
                "text": "Vencimiento: 14/12/26\nSaldo en Pesos: $ 12,34",
            },
            {
                "id": "mail-bad",
                "mail_uid": 42,
                "document_id": 10,
                "slug": "unsupported-bank",
                "text": "unparseable",
            },
        ]
        payload = shlex.quote(json.dumps(events))
        result, calls, archived = self.run_wrapper(f"printf '%s\\n' {payload}")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(calls, ["collect", "archive"])
        self.assertEqual(json.loads(archived), [{"mail_uid": 41, "document_id": 9}])
        self.assertIn("Reminder delivery failed for mail-bad", result.stderr)

    def test_total_collection_failure_skips_archive_and_exits_nonzero(self):
        result, calls, archived = self.run_wrapper(
            "printf 'imap error\\n' >&2; return 1"
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, ["collect"])
        self.assertIsNone(archived)
        self.assertIn("imap error", result.stderr)

    def test_collect_failure_after_output_propagates_pipefail_status(self):
        event = {
            "id": "mail-ff",
            "mail_uid": 41,
            "document_id": 9,
            "slug": "bapro-mastercard",
            "received_date": "2026-12-03",
            "text": "Vencimiento: 14/12/26\nSaldo en Pesos: $ 12,34",
        }
        payload = shlex.quote(json.dumps([event]))
        result, calls, archived = self.run_wrapper(
            f"printf '%s\\n' {payload}; return 2"
        )
        self.assertEqual(result.returncode, 2)
        self.assertEqual(calls, ["collect", "archive"])
        self.assertEqual(json.loads(archived), [{"mail_uid": 41, "document_id": 9}])

    def test_archive_failure_propagates_nonzero_exit(self):
        event = {
            "id": "mail-ff",
            "mail_uid": 41,
            "document_id": 9,
            "slug": "bapro-mastercard",
            "received_date": "2026-12-03",
            "text": "Vencimiento: 14/12/26\nSaldo en Pesos: $ 12,34",
        }
        payload = shlex.quote(json.dumps([event]))
        result, calls, archived = self.run_wrapper(
            f"printf '%s\\n' {payload}", archive_exit=3
        )
        self.assertEqual(result.returncode, 3)
        self.assertEqual(calls, ["collect", "archive"])
        self.assertEqual(json.loads(archived), [{"mail_uid": 41, "document_id": 9}])


if __name__ == "__main__":
    unittest.main()
