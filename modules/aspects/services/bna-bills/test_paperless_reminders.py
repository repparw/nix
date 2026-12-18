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

    def _bank_email(self, day=14, month=12, year=2026):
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

    def _message(self, uid, msgid, date="04-Dec-2026 01:00:00 +0000", **due):
        return (
            f'{uid} (X-GM-MSGID {msgid} INTERNALDATE "{date}")'.encode(),
            self._bank_email(**due),
        )

    def run_cli_args(self, args, *, stdin_data="", write=False, success=True):
        command = [
            sys.executable,
            reminders.__file__,
            str(engine_path),
            "--ledger",
            str(self.ledger),
            *args,
        ]
        env = (
            {
                "NEXTCLOUD_CALDAV_URL": self.url,
                "NEXTCLOUD_USER": "fixture",
                "NEXTCLOUD_APP_PASSWORD": "fixture",
            }
            if write
            else {}
        )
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

    def watermark(self, after_uid, uid_validity):
        return int(
            self.run_cli_args(
                ["--uid-validity", str(uid_validity), "--watermark", str(after_uid)]
            ).strip()
        )

    def commit(self, uid_validity, payload):
        self.run_cli_args(
            ["--uid-validity", str(uid_validity), "--commit"],
            stdin_data=json.dumps(payload),
        )

    def deliver_batch(self, uid_validity, batch, *, success=True):
        out = self.run_cli_args(
            ["--write", "--archive-ready", "--uid-validity", str(uid_validity)],
            stdin_data=json.dumps(batch),
            write=True,
            success=success,
        )
        return json.loads(out) if out.strip() else None

    def test_watermark_advancement_steady_state(self):
        messages = {
            101 + i: self._message(
                101 + i, 1000 + i, day=10, month=(i % 12) + 1, year=2022 + i // 12
            )
            for i in range(50)
        }
        uids = {str(u) for u in messages}
        mailbox = FakeMailbox(messages, inbox=uids, imported=uids)
        match_calls = 0

        def match(slug, checksums):
            nonlocal match_calls
            match_calls += 1
            return 500 + match_calls, "readable"

        now = dt.datetime(2026, 12, 4, 2, tzinfo=dt.timezone.utc)
        start = self.watermark(100, 2)
        self.assertEqual(start, 100)
        batch = intake.collect_batch(mailbox, start, now, match)
        self.assertEqual(
            (mailbox.fetches, match_calls, batch["last_uid"]), (50, 50, 150)
        )

        ready = self.deliver_batch(2, batch)
        cleared = []
        archived = intake.archive(mailbox, ready["ready"], start, cleared.append)
        self.assertEqual(len(cleared), 50)
        self.commit(2, {**archived, "last_uid": ready["last_uid"]})

        # Steady-state second run: zero fetches, zero match calls, zero archive searches
        mailbox.fetches = mailbox.archive_searches = match_calls = 0
        start2 = self.watermark(100, 2)
        self.assertEqual(start2, 150)
        batch2 = intake.collect_batch(mailbox, start2, now, match)
        self.assertEqual((mailbox.fetches, match_calls, batch2["events"]), (0, 0, []))
        self.assertEqual(self.deliver_batch(2, batch2), {"ready": [], "last_uid": 150})
        self.assertEqual(mailbox.archive_searches, 0)

    def test_import_grace_holds_watermark(self):
        mailbox = FakeMailbox(
            {
                45: self._message(
                    45, 255, "04-Dec-2026 01:30:00 +0000", day=1, month=12
                ),
                48: self._message(
                    48, 256, "04-Dec-2026 01:35:00 +0000", day=2, month=11
                ),
            }
        )
        in_grace = dt.datetime(2026, 12, 4, 1, 50, tzinfo=dt.timezone.utc)
        after_grace = dt.datetime(2026, 12, 4, 2, 30, tzinfo=dt.timezone.utc)
        pdf48 = hashlib.sha256(b"pdf-2026-11-2").hexdigest()

        # UID 45 pending in grace holds watermark at 44 even though UID 48 matched
        pending = intake.collect_batch(
            mailbox,
            40,
            in_grace,
            lambda s, c: (99, "readable") if c == [pdf48] else (None, None),
        )
        self.assertEqual(pending["last_uid"], 44)
        self.assertEqual([e["mail_uid"] for e in pending["events"]], [48])

        # Advances past both once UID 45 matches or grace expires into a review task
        matched = intake.collect_batch(
            mailbox, 44, in_grace, lambda s, c: (100, "readable")
        )
        self.assertEqual(matched["last_uid"], 48)
        reviewed = intake.collect_batch(
            mailbox, 44, after_grace, lambda s, c: (9, None)
        )
        self.assertEqual(reviewed["last_uid"], 48)
        self.assertEqual(reviewed["events"][0]["reason"], "unreadable-import")

    def test_archive_retry_dedup_and_caldav_failure(self):
        event = {
            "id": "mail-ff",
            "mail_uid": 41,
            "document_id": 9,
            "slug": "bapro-mastercard",
            "received_date": "2026-12-03",
            "text": "Vencimiento: 14/12/26\nSaldo en Pesos: $ 12,34",
        }
        batch = {"events": [event], "last_uid": 41}
        mailbox = FakeMailbox(inbox={"41"})
        cleared = []

        # CalDAV failure exits non-zero, emits no batch payload, preserves watermark
        self.unavailable = True
        self.assertIsNone(self.deliver_batch(2, batch, success=False))
        self.assertEqual(self.watermark(40, 2), 40)
        self.unavailable = False
        self.calls.clear()

        # Unlabelled inbox message is deferred in pending_uids and clamps watermark
        ready = self.deliver_batch(2, batch)
        self.assertEqual(len(self.calls), 1)
        deferred = intake.archive(mailbox, ready["ready"], 40, cleared.append)
        self.assertEqual(deferred, {"archived": [], "pending_uids": [41]})
        self.assertEqual(cleared, [])
        self.commit(2, {**deferred, "last_uid": ready["last_uid"]})
        self.assertEqual(self.watermark(40, 2), 40)

        # Label arrives, STORE fails -> no CalDAV replay, watermark unchanged
        self.calls.clear()
        mailbox.imported.add("41")
        mailbox.fail_store = True
        ready2 = self.deliver_batch(2, batch)
        self.assertEqual(self.calls, [])
        with self.assertRaisesRegex(RuntimeError, "archive failed"):
            intake.archive(mailbox, ready2["ready"], 40, cleared.append)
        self.assertEqual(self.watermark(40, 2), 40)

        # STORE succeeds -> confirmed; already-archived also confirms; replay deduplicated
        mailbox.fail_store = False
        done = intake.archive(mailbox, ready2["ready"], 40, cleared.append)
        self.assertEqual(done, {"archived": ready2["ready"], "pending_uids": []})
        self.assertEqual(cleared, [9])
        again = intake.archive(mailbox, ready2["ready"], 40, cleared.append)
        self.assertEqual(again, {"archived": ready2["ready"], "pending_uids": []})
        self.commit(2, {**done, "last_uid": ready2["last_uid"]})
        self.assertEqual(self.watermark(40, 2), 41)
        self.assertEqual(self.deliver_batch(2, batch)["ready"], [])
        self.assertEqual(self.calls, [])

    def test_shadow_mode_and_uidvalidity_isolation(self):
        mailbox = FakeMailbox(
            {105: self._message(105, 299)}, inbox={"105"}, imported={"105"}
        )
        now = dt.datetime(2026, 12, 4, 2, tzinfo=dt.timezone.utc)
        batch = intake.collect_batch(mailbox, 100, now, lambda s, c: (11, "readable"))

        # Shadow mode is read-only: no ledger, no CalDAV calls, watermark stays at 100
        self.assertIn(
            "validated",
            self.run_cli_args([], stdin_data=json.dumps(batch), write=False),
        )
        self.assertFalse(self.ledger.exists())
        self.assertEqual(self.calls, [])
        self.assertEqual(self.watermark(100, 2), 100)

        # Live delivery under UIDVALIDITY 2 delivers & archives UID 105 once
        ready = self.deliver_batch(2, batch)
        self.assertEqual(len(self.calls), 1)
        cleared = []
        done = intake.archive(mailbox, ready["ready"], 100, cleared.append)
        self.commit(2, {**done, "last_uid": ready["last_uid"]})
        self.assertEqual((self.watermark(100, 2), self.watermark(120, 2)), (105, 120))
        self.commit(2, {"last_uid": 102})
        self.assertEqual(self.watermark(100, 2), 105)

        # Rebuilt mailbox (UIDVALIDITY 3) resets watermark and archive dedup, no CalDAV replay
        self.assertEqual(self.watermark(100, 3), 100)
        rebuilt = FakeMailbox(
            {105: self._message(105, 299)}, inbox={"105"}, imported={"105"}
        )
        batch3 = intake.collect_batch(rebuilt, 100, now, lambda s, c: (11, "readable"))
        self.calls.clear()
        ready3 = self.deliver_batch(3, batch3)
        self.assertEqual(self.calls, [])
        self.assertEqual(ready3["ready"], [{"mail_uid": 105, "document_id": 11}])
        done3 = intake.archive(rebuilt, ready3["ready"], 100, cleared.append)
        self.assertEqual(rebuilt.inbox, set())
        self.commit(3, {**done3, "last_uid": ready3["last_uid"]})
        self.assertEqual(self.deliver_batch(3, batch3)["ready"], [])


class FakeMailbox:
    def __init__(self, messages=None, inbox=None, imported=None):
        self.messages = messages or {}
        self.inbox = set(inbox or ())
        self.imported = set(imported or ())
        self.fail_store = False
        self.fetches = 0
        self.archive_searches = 0

    def uid(self, method, *args):
        if method == "SEARCH":
            query = args[-1]
            if "in:inbox" in query:
                self.archive_searches += 1
                uid = args[2]
                pool = (
                    self.inbox & self.imported
                    if "label:paperless-imported" in query
                    else self.inbox
                )
                return "OK", [uid.encode() if uid in pool else b""]
            first = int(args[2].split(":")[0])
            matched = [str(u).encode() for u in sorted(self.messages) if u >= first]
            return "OK", [b" ".join(matched)]
        if method == "FETCH":
            assert "BODY.PEEK[]" in args[1]
            self.fetches += 1
            return "OK", [self.messages[int(args[0])]]
        if method == "STORE":
            if self.fail_store:
                return "NO", []
            self.inbox.remove(args[0])
            return "OK", []
        raise AssertionError(method)


if __name__ == "__main__":
    unittest.main()
