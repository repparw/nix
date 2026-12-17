import importlib.util
import json
import sqlite3
import subprocess
import tempfile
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

    def _bank_email(self, day, month, year):
        mail = EmailMessage()
        mail["From"] = "info@eresumen.com"
        mail["Subject"] = "Resumen Mastercard"
        mail.set_content(
            f"Vencimiento: {day:02d}/{month:02d}/{year}\n"
            "Saldo en Pesos: $ 13.240,00\nSaldo en Dólares: U$S 2,00"
        )
        mail.add_attachment(
            f"pdf-{year}-{month}-{day}".encode(),
            maintype="application",
            subtype="pdf",
            filename="resumen.pdf",
        )
        return mail.as_bytes()

    def run_cli_args(self, args, *, stdin_data="", write=False, success=True):
        command = [
            sys.executable,
            reminders.__file__,
            str(engine_path),
            "--ledger",
            str(self.ledger),
            *args,
        ]
        env = {}
        if write:
            env = {
                "NEXTCLOUD_CALDAV_URL": self.url,
                "NEXTCLOUD_USER": "fixture",
                "NEXTCLOUD_APP_PASSWORD": "fixture",
            }
        result = subprocess.run(
            command,
            env=env,
            input=stdin_data,
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertEqual(result.returncode, 0 if success else 1, result.stderr)
        return result.stdout

    def read_watermark(self, after_uid, uid_validity):
        return int(
            self.run_cli_args(
                ["--read-watermark", str(after_uid), str(uid_validity)]
            ).strip()
        )

    def commit_state(self, uid_validity, last_uid, archived_items=None):
        args = ["--commit-watermark", str(uid_validity), str(last_uid)]
        stdin_data = ""
        if archived_items is not None:
            args.append("--commit-archived")
            stdin_data = json.dumps(archived_items)
        self.run_cli_args(args, stdin_data=stdin_data)

    def test_fifty_historical_emails_steady_state(self):
        base_after_uid = 100
        uid_validity = 2
        messages = {}
        for idx in range(50):
            uid = base_after_uid + 1 + idx
            year = 2022 + idx // 12
            month = (idx % 12) + 1
            messages[uid] = (
                f'{uid} (X-GM-MSGID {1000 + idx} INTERNALDATE "04-Dec-2026 01:00:00 +0000")'.encode(),
                self._bank_email(10, month, year),
            )

        class Mailbox:
            def __init__(self):
                self.fetches = 0
                self.archive_searches = 0

            def uid(self, method, *args):
                if method == "SEARCH":
                    if "in:inbox" in args[-1]:
                        self.archive_searches += 1
                        return "OK", [args[2].encode()]
                    first_uid = int(args[2].split(":")[0])
                    matched = [
                        str(u).encode() for u in sorted(messages) if u >= first_uid
                    ]
                    return "OK", [b" ".join(matched)]
                if method == "FETCH":
                    uid_bytes, fields = args
                    assert "BODY.PEEK[]" in fields
                    self.fetches += 1
                    return "OK", [messages[int(uid_bytes)]]
                if method == "STORE":
                    return "OK", []
                raise AssertionError(f"Unexpected IMAP method {method}")

        mailbox = Mailbox()
        match_calls = 0

        def match(slug, checksums):
            nonlocal match_calls
            match_calls += 1
            return 500 + match_calls, "readable"

        now = dt.datetime(2026, 12, 4, 2, tzinfo=dt.timezone.utc)

        # Run 1: fetches and matches all 50 historical messages
        start_uid = self.read_watermark(base_after_uid, uid_validity)
        self.assertEqual(start_uid, base_after_uid)
        batch1 = intake.collect_batch(mailbox, start_uid, now, match)
        self.assertEqual(mailbox.fetches, 50)
        self.assertEqual(match_calls, 50)
        self.assertEqual(batch1["last_uid"], base_after_uid + 50)
        ready1 = json.loads(
            self.run_cli_args(
                ["--write", "--archive-ready", "--uid-validity", str(uid_validity)],
                stdin_data=json.dumps(batch1),
                write=True,
            )
        )
        self.assertEqual(len(ready1), 50)
        cleared = []
        intake.archive(mailbox, ready1, start_uid, cleared.append)
        self.assertEqual(len(cleared), 50)
        self.commit_state(uid_validity, batch1["last_uid"], ready1)

        # Run 2: steady state issues zero BODY.PEEK[] fetches, zero match calls, zero archives
        mailbox.fetches = 0
        mailbox.archive_searches = 0
        match_calls = 0
        cleared.clear()
        start_uid2 = self.read_watermark(base_after_uid, uid_validity)
        self.assertEqual(start_uid2, base_after_uid + 50)
        batch2 = intake.collect_batch(mailbox, start_uid2, now, match)
        self.assertEqual(mailbox.fetches, 0)
        self.assertEqual(match_calls, 0)
        self.assertEqual(batch2["events"], [])
        self.assertEqual(batch2["last_uid"], base_after_uid + 50)
        ready2 = json.loads(
            self.run_cli_args(
                ["--write", "--archive-ready", "--uid-validity", str(uid_validity)],
                stdin_data=json.dumps(batch2),
                write=True,
            )
        )
        self.assertEqual(ready2, [])
        intake.archive(mailbox, ready2, start_uid2, cleared.append)
        self.assertEqual(mailbox.archive_searches, 0)
        self.assertEqual(cleared, [])

    def test_import_grace_holds_watermark_until_resolved(self):
        messages = {
            45: (
                b'45 (X-GM-MSGID 255 INTERNALDATE "04-Dec-2026 01:30:00 +0000")',
                self._bank_email(1, 12, 2026),
            ),
            48: (
                b'48 (X-GM-MSGID 256 INTERNALDATE "04-Dec-2026 01:35:00 +0000")',
                self._bank_email(2, 11, 2026),
            ),
        }

        class Mailbox:
            def uid(self, method, *args):
                if method == "SEARCH":
                    first_uid = int(args[2].split(":")[0])
                    matched = [
                        str(u).encode() for u in sorted(messages) if u >= first_uid
                    ]
                    return "OK", [b" ".join(matched)]
                return "OK", [messages[int(args[0])]]

        mailbox = Mailbox()
        in_grace_now = dt.datetime(2026, 12, 4, 1, 50, tzinfo=dt.timezone.utc)
        after_grace_now = dt.datetime(2026, 12, 4, 2, 30, tzinfo=dt.timezone.utc)

        # UID 45 is inside IMPORT_GRACE (pending); UID 48 is already matched.
        # Watermark must hold at pending_uid - 1 = 44.
        pdf48 = hashlib.sha256(b"pdf-2026-11-2").hexdigest()
        batch_pending = intake.collect_batch(
            mailbox,
            40,
            in_grace_now,
            lambda slug, checksums: (
                (99, "readable") if checksums == [pdf48] else (None, None)
            ),
        )
        self.assertEqual(batch_pending["pending_uids"], [45])
        self.assertEqual(batch_pending["last_uid"], 44)
        self.assertEqual([e["mail_uid"] for e in batch_pending["events"]], [48])

        # Once match_statement() succeeds for UID 45, watermark advances past both to 48.
        batch_matched = intake.collect_batch(
            mailbox,
            44,
            in_grace_now,
            lambda slug, checksums: (100, "readable"),
        )
        self.assertEqual(batch_matched["pending_uids"], [])
        self.assertEqual(batch_matched["last_uid"], 48)

        # Alternatively, once IMPORT_GRACE expires and import_failure() emits a review task,
        # watermark also advances past UID 45.
        batch_review = intake.collect_batch(
            mailbox,
            44,
            after_grace_now,
            lambda slug, checksums: (9, None),
        )
        self.assertEqual(batch_review["pending_uids"], [])
        self.assertEqual(batch_review["last_uid"], 48)
        self.assertEqual(batch_review["events"][0]["reason"], "unreadable-import")

    def test_archive_failure_retry_and_deduplication(self):
        uid_validity = 2
        base_after_uid = 40
        event = {
            "id": "mail-ff",
            "mail_uid": 41,
            "document_id": 9,
            "slug": "bapro-mastercard",
            "received_date": "2026-12-03",
            "text": "Vencimiento: 14/12/26\nSaldo en Pesos: $ 12,34",
        }
        batch = {"events": [event], "last_uid": 41, "pending_uids": []}

        class FlakyInbox:
            def __init__(self):
                self.inbox = {"41"}
                self.imported = set()
                self.fail_store = True
                self.searches = 0

            def uid(self, method, *args):
                if method == "SEARCH":
                    self.searches += 1
                    uid = args[2]
                    query = args[-1]
                    if "label:paperless-imported" in query:
                        matched = uid in self.inbox & self.imported
                    elif "in:inbox" in query:
                        matched = uid in self.inbox
                    else:
                        raise AssertionError(query)
                    return "OK", [uid.encode() if matched else b""]
                if method == "STORE":
                    if self.fail_store:
                        return "NO", []
                    self.inbox.remove(args[0])
                    return "OK", []
                raise AssertionError(method)

        inbox = FlakyInbox()
        cleared = []

        # Run 1: CalDAV delivery succeeds, but message is still in inbox awaiting
        # label:paperless-imported -> archive() defers it and watermark stays retryable
        ready1 = json.loads(
            self.run_cli_args(
                ["--write", "--archive-ready", "--uid-validity", str(uid_validity)],
                stdin_data=json.dumps(batch),
                write=True,
            )
        )
        self.assertEqual(ready1, [{"mail_uid": 41, "document_id": 9}])
        self.assertEqual(len(self.calls), 1)
        result1 = intake.archive(inbox, ready1, base_after_uid, cleared.append)
        self.assertEqual(result1, {"archived": [], "pending_uids": [41]})
        self.assertEqual(inbox.inbox, {"41"})
        self.assertEqual(cleared, [])
        self.commit_state(uid_validity, batch["last_uid"], result1)
        self.assertEqual(
            self.read_watermark(base_after_uid, uid_validity), base_after_uid
        )

        # Run 2: label arrives, no CalDAV PUT, STORE fails -> state not committed
        self.calls.clear()
        inbox.imported.add("41")
        ready2 = json.loads(
            self.run_cli_args(
                ["--write", "--archive-ready", "--uid-validity", str(uid_validity)],
                stdin_data=json.dumps(batch),
                write=True,
            )
        )
        self.assertEqual(self.calls, [])
        self.assertEqual(ready2, [{"mail_uid": 41, "document_id": 9}])
        with self.assertRaisesRegex(RuntimeError, "archive failed"):
            intake.archive(inbox, ready2, base_after_uid, cleared.append)
        self.assertEqual(
            self.read_watermark(base_after_uid, uid_validity), base_after_uid
        )
        self.assertEqual(cleared, [])

        # Run 3: no CalDAV PUT, archive() succeeds and returns confirmed acknowledgement
        self.calls.clear()
        inbox.fail_store = False
        inbox.searches = 0
        ready3 = json.loads(
            self.run_cli_args(
                ["--write", "--archive-ready", "--uid-validity", str(uid_validity)],
                stdin_data=json.dumps(batch),
                write=True,
            )
        )
        self.assertEqual(self.calls, [])
        self.assertEqual(ready3, [{"mail_uid": 41, "document_id": 9}])
        result3 = intake.archive(inbox, ready3, base_after_uid, cleared.append)
        self.assertEqual(
            result3,
            {"archived": [{"mail_uid": 41, "document_id": 9}], "pending_uids": []},
        )
        self.assertEqual(inbox.searches, 1)
        self.assertEqual(inbox.inbox, set())
        self.assertEqual(cleared, [9])
        # Already archived in Gmail is confirmed rather than deferred
        cleared.clear()
        already_archived = intake.archive(inbox, ready3, base_after_uid, cleared.append)
        self.assertEqual(
            already_archived,
            {"archived": [{"mail_uid": 41, "document_id": 9}], "pending_uids": []},
        )
        self.assertEqual(cleared, [9])
        self.commit_state(uid_validity, batch["last_uid"], result3)
        self.assertEqual(self.read_watermark(base_after_uid, uid_validity), 41)

        # Run 4: replaying the same event skips both CalDAV PUT and archive()
        self.calls.clear()
        inbox.searches = 0
        cleared.clear()
        ready4 = json.loads(
            self.run_cli_args(
                ["--write", "--archive-ready", "--uid-validity", str(uid_validity)],
                stdin_data=json.dumps(batch),
                write=True,
            )
        )
        self.assertEqual(self.calls, [])
        self.assertEqual(ready4, [])
        result4 = intake.archive(inbox, ready4, base_after_uid, cleared.append)
        self.assertEqual(result4, {"archived": [], "pending_uids": []})
        self.assertEqual(inbox.searches, 0)
        self.assertEqual(cleared, [])

    def test_caldav_error_exits_nonzero_and_preserves_watermark(self):
        uid_validity = 2
        base_after_uid = 40
        event = {
            "id": "mail-aa",
            "mail_uid": 41,
            "document_id": 9,
            "slug": "bapro-mastercard",
            "received_date": "2026-12-03",
            "text": "Vencimiento: 14/12/26\nSaldo en Pesos: $ 12,34",
        }
        batch = {"events": [event], "last_uid": 41, "pending_uids": []}
        self.unavailable = True
        self.run_cli_args(
            ["--write", "--archive-ready", "--uid-validity", str(uid_validity)],
            stdin_data=json.dumps(batch),
            write=True,
            success=False,
        )
        # Watermark must remain at base_after_uid because delivery failed
        self.assertEqual(
            self.read_watermark(base_after_uid, uid_validity), base_after_uid
        )

    def test_watermark_uidvalidity_and_shadow_mode(self):
        base_after_uid = 100
        uid_validity = 2
        messages = {
            105: (
                b'105 (X-GM-MSGID 299 INTERNALDATE "04-Dec-2026 01:00:00 +0000")',
                self._bank_email(14, 12, 2026),
            ),
        }

        class Mailbox:
            def __init__(self):
                self.inbox = {"105"}
                self.imported = {"105"}
                self.fetches = 0

            def uid(self, method, *args):
                if method == "SEARCH":
                    query = args[-1]
                    if "in:inbox" in query:
                        uid = args[2]
                        matched = (
                            uid in self.inbox & self.imported
                            if "label:paperless-imported" in query
                            else uid in self.inbox
                        )
                        return "OK", [uid.encode() if matched else b""]
                    first_uid = int(args[2].split(":")[0])
                    matched = [
                        str(u).encode() for u in sorted(messages) if u >= first_uid
                    ]
                    return "OK", [b" ".join(matched)]
                if method == "FETCH":
                    self.fetches += 1
                    return "OK", [messages[int(args[0])]]
                if method == "STORE":
                    self.inbox.remove(args[0])
                    return "OK", []
                raise AssertionError(method)

        mailbox = Mailbox()
        now = dt.datetime(2026, 12, 4, 2, tzinfo=dt.timezone.utc)

        # Fresh ledger falls back to afterUid
        self.assertEqual(self.read_watermark(base_after_uid, uid_validity), 100)

        # Shadow mode validation is read-only: no reminder, no ledger, no watermark commit
        shadow_batch = intake.collect_batch(
            mailbox, base_after_uid, now, lambda slug, checksums: (11, "readable")
        )
        self.assertEqual(shadow_batch["last_uid"], 105)
        stdout = self.run_cli_args([], stdin_data=json.dumps(shadow_batch), write=False)
        self.assertIn("validated", stdout)
        self.assertFalse(self.ledger.exists())
        self.assertEqual(self.calls, [])
        self.assertEqual(self.tasks, {})
        self.assertEqual(self.read_watermark(base_after_uid, uid_validity), 100)

        # Switching to live delivery with the same UIDVALIDITY delivers and archives 105 once
        start_uid = self.read_watermark(base_after_uid, uid_validity)
        self.assertEqual(start_uid, 100)
        live_batch = intake.collect_batch(
            mailbox, start_uid, now, lambda slug, checksums: (11, "readable")
        )
        ready = json.loads(
            self.run_cli_args(
                ["--write", "--archive-ready", "--uid-validity", str(uid_validity)],
                stdin_data=json.dumps(live_batch),
                write=True,
            )
        )
        self.assertEqual(ready, [{"mail_uid": 105, "document_id": 11}])
        self.assertEqual(len(self.calls), 1)
        self.assertEqual(len(self.tasks), 1)
        cleared = []
        archive_result = intake.archive(mailbox, ready, start_uid, cleared.append)
        self.assertEqual(archive_result, {"archived": ready, "pending_uids": []})
        self.assertEqual(mailbox.inbox, set())
        self.assertEqual(cleared, [11])
        self.commit_state(uid_validity, live_batch["last_uid"], archive_result)

        # Subsequent live run starts at 106 and skips 105 (delivered exactly once)
        mailbox.fetches = 0
        self.calls.clear()
        next_start = self.read_watermark(base_after_uid, uid_validity)
        self.assertEqual(next_start, 105)
        steady_batch = intake.collect_batch(
            mailbox, next_start, now, lambda slug, checksums: (11, "readable")
        )
        self.assertEqual(mailbox.fetches, 0)
        self.assertEqual(steady_batch["events"], [])
        self.assertEqual(self.calls, [])

        # Matching UIDVALIDITY returns max(afterUid, stored)
        self.assertEqual(self.read_watermark(120, uid_validity), 120)
        # Watermark never regresses for the same UIDVALIDITY
        self.commit_state(uid_validity, 102)
        self.assertEqual(self.read_watermark(100, uid_validity), 105)

        # Different UIDVALIDITY falls back to afterUid and scopes archive deduplication:
        # reusing UID 105 and document 11 in the rebuilt mailbox archives the new copy
        # without issuing a second CalDAV write.
        new_uid_validity = 3
        start_uid_v3 = self.read_watermark(base_after_uid, new_uid_validity)
        self.assertEqual(start_uid_v3, 100)
        rebuilt_mailbox = Mailbox()
        rebuilt_batch = intake.collect_batch(
            rebuilt_mailbox,
            start_uid_v3,
            now,
            lambda slug, checksums: (11, "readable"),
        )
        self.assertEqual(rebuilt_mailbox.fetches, 1)
        self.assertEqual(rebuilt_batch["last_uid"], 105)
        self.calls.clear()
        ready_v3 = json.loads(
            self.run_cli_args(
                [
                    "--write",
                    "--archive-ready",
                    "--uid-validity",
                    str(new_uid_validity),
                ],
                stdin_data=json.dumps(rebuilt_batch),
                write=True,
            )
        )
        self.assertEqual(self.calls, [])
        self.assertEqual(ready_v3, [{"mail_uid": 105, "document_id": 11}])
        cleared_v3 = []
        archive_result_v3 = intake.archive(
            rebuilt_mailbox, ready_v3, start_uid_v3, cleared_v3.append
        )
        self.assertEqual(archive_result_v3, {"archived": ready_v3, "pending_uids": []})
        self.assertEqual(rebuilt_mailbox.inbox, set())
        self.assertEqual(cleared_v3, [11])
        self.commit_state(
            new_uid_validity, rebuilt_batch["last_uid"], archive_result_v3
        )
        self.assertEqual(self.read_watermark(base_after_uid, new_uid_validity), 105)
        # Replaying the same batch within UIDVALIDITY 3 is now deduplicated
        ready_v3_replay = json.loads(
            self.run_cli_args(
                [
                    "--write",
                    "--archive-ready",
                    "--uid-validity",
                    str(new_uid_validity),
                ],
                stdin_data=json.dumps(rebuilt_batch),
                write=True,
            )
        )
        self.assertEqual(ready_v3_replay, [])
        self.assertEqual(self.calls, [])


if __name__ == "__main__":
    unittest.main()
