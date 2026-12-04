import importlib.util
import io
import sys
import unittest
import datetime as dt
import hashlib
from email.message import EmailMessage
from pathlib import Path
from urllib.error import HTTPError

engine_path = Path(sys.argv.pop(1))


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


reminders = load("reminders", Path(__file__).with_name("paperless_reminders.py"))
engine = load("bna_bills", engine_path)
intake = load("paperless_mail_intake", Path(__file__).with_name("paperless_mail_intake.py"))


class ReminderTests(unittest.TestCase):
    def test_mastercard_email_and_review_paths(self):
        mail = EmailMessage()
        mail["From"] = "info@eresumen.com"
        mail["Subject"] = "Resumen Mastercard"
        mail.set_content("Vencimiento: 01/12/26\nSaldo en Pesos: $ 13.240,00\nSaldo en Dólares: U$S 2,00")
        mail.add_attachment(b"synthetic-pdf", maintype="application", subtype="pdf", filename="resumen.pdf")

        class Mailbox:
            def uid(self, method, *args):
                if method == "SEARCH":
                    return "OK", [b"40 41"]
                self_uid, fields = args
                assert self_uid == b"41" and "BODY.PEEK[]" in fields
                return "OK", [(b'41 (X-GM-MSGID 255 INTERNALDATE "04-Dec-2026 01:00:00 +0000")',
                               mail.as_bytes())]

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
        self.assertEqual(task["uid"], "bill-review-ff-unreadable-import@epsilon")
        self.assertIn("DUE;VALUE=DATE:20261203", task["ics"])
        self.assertIn("https://mail.google.com/mail/u/0/#all/ff", task["ics"].replace("\r\n ", ""))
        self.assertNotIn("13.240", task["ics"])
        self.assertEqual(list(intake.collect(Mailbox(), 40, now - dt.timedelta(minutes=45),
                                             lambda slug, checksums: (9, None))), [])

        unsupported, review = reminders.decide(engine, {**event, "text": "Unsupported layout"})
        self.assertTrue(review)
        self.assertEqual(unsupported["uid"], "bill-review-ff-unrecognized-layout@epsilon")

    def test_archive_only_acknowledged_imports(self):
        class Inbox:
            inbox = {"41", "42"}
            imported = {"41"}

            def uid(self, method, *args):
                if method == "SEARCH":
                    uid = args[2]
                    return "OK", [uid.encode() if uid in self.inbox & self.imported else b""]
                uid, mutation, labels = args
                self.inbox.remove(uid)
                assert (mutation, labels) == ("-X-GM-LABELS", r"(\Inbox)")
                return "OK", []

        client = Inbox()
        cleared = set()
        for _ in range(2):
            intake.archive(client, [{"mail_uid": 41, "document_id": 9}], 40, cleared.add)
        self.assertEqual(client.inbox, {"42"})
        self.assertEqual(cleared, {9})

    def test_bank_layouts(self):
        cases = [
            ("bna-mastercard", "Vencimiento actual: 25-Nov-26 Saldo Actual: $ 93.399,12 "
             "Pago Minimo: $ 10.340,00 SALDO ACTUAL 93.399,12 34,13", "20261125"),
            ("bna-visa", "VENCIMIENTO SALDO $ 01 Dec 26 20.336,36 "
             "SUC: 123 SALDO U$S 23,52 PAGO MIN. $ 800,00", "20261201"),
            ("bapro-visa", "VENCIMIENTO SALDO $ SALDO U$S PAGO MIN.$ PAGO MIN.U$S\n"
             "01 Dic 26 191.291,52 79,95 81.780,00 -,--", "20261201"),
        ]
        for slug, statement, due in cases:
            with self.subTest(slug=slug):
                result = reminders.reminder_from_statement(engine, slug, statement)
                self.assertIn(f"DUE;VALUE=DATE:{due}", result["ics"])
                self.assertEqual(result["uid"], engine.build_uid(
                    slug, f"{due[:4]}-{due[4:6]}-{due[6:]}",
                ))
                with self.assertRaises(ValueError):
                    reminders.reminder_from_statement(engine, slug, "")

    def test_repeated_event_preserves_existing_task(self):
        calendar = {}

        class Created:
            status = 201

            def __enter__(self):
                return self

            def __exit__(self, *_):
                pass

        def transport(request, *, timeout):
            self.assertEqual(request.get_method(), "PUT")
            self.assertEqual(request.get_header("If-none-match"), "*")
            if request.full_url in calendar:
                raise HTTPError(request.full_url, 412, "Exists", {}, io.BytesIO())
            calendar[request.full_url] = request.data
            return Created()

        item = {"uid": "bill-example@cf-bills", "ics": "STATUS:NEEDS-ACTION"}
        arguments = ("https://calendar.example/bills", "test", "fixture", item, transport)
        self.assertTrue(reminders.create_missing_reminder(*arguments))
        key = next(iter(calendar))
        calendar[key] = b"STATUS:COMPLETED"
        self.assertFalse(reminders.create_missing_reminder(*arguments))
        self.assertEqual(calendar[key], b"STATUS:COMPLETED")


if __name__ == "__main__":
    unittest.main()
