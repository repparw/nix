import importlib.util
import io
import sys
import unittest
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


class ReminderTests(unittest.TestCase):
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
