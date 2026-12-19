"""Offline tests for BNA statement parsing and VTODO ICS formatting."""

import datetime
import unittest

import bna_bills

# Real statement layouts (pdftotext default mode) with redacted balances:
# the committed fixtures keep the exact label/number shape of the six
# historical statements but not the real amounts or account numbers.
VISA_TEXT = "\n".join(
    [
        "CIERRE ACTUAL: 01 Oct 26",
        "VENCIMIENTO",
        "SALDO $",
        "14 Oct 26",
        "16.999,00",
        "",
        "SUC: 030 CAR:1",
        "",
        "SALDO U$S",
        "0,00",
        "",
        "PAGO MIN. $",
        "1.999,00",
        "",
        "PAGO MIN. U$S",
    ]
)

MASTERCARD_TEXT = "\n".join(
    [
        "Límite Contado",
        "$",
        "Lím.Prést. Financiación $",
        "Diciembre-26",
        "92.999,00",
        "U$S",
        "1.999.000,00",
        "0,00",
        "Proximo Cierre",
        ":",
        "Proximo Vencimiento :",
        "17-Dic-26",
        ":",
        "12-Nov-26",
        "Saldo Actual:",
        "$",
        "93.999,00",
        "Vencimiento actual",
        ":",
        "25-Nov-26",
        "Pago Minimo:",
        "$",
        "10.999,00",
        "RESUMEN CONSOLIDADO",
        "28-Oct-26",
        "SALDO ACTUAL",
        "93.999,00",
        "0,00",
        "PAGO MINIMO",
    ]
)

NOW = datetime.datetime(2026, 11, 27, 12, 0, 0, tzinfo=datetime.timezone.utc)


class Dates(unittest.TestCase):
    def test_converts_bna_dates(self):
        self.assertEqual(bna_bills.parse_statement_date("14 Oct 26"), "2026-10-14")
        self.assertEqual(bna_bills.parse_statement_date("25-Nov-26"), "2026-11-25")
        self.assertEqual(bna_bills.parse_statement_date("12 Ago 26"), "2026-08-12")
        self.assertEqual(bna_bills.parse_statement_date("30-Dic-26"), "2026-12-30")

    def test_rejects_impossible_dates(self):
        self.assertIsNone(bna_bills.parse_statement_date("31 Feb 26"))
        self.assertIsNone(bna_bills.parse_statement_date("1/13/26"))
        self.assertIsNone(bna_bills.parse_statement_date("soon"))


class StatementParsing(unittest.TestCase):
    def test_parses_a_visa_summary_block(self):
        parsed = bna_bills.parse_statement(VISA_TEXT, "bna-visa")
        self.assertEqual(parsed["dueDate"], "2026-10-14")
        self.assertEqual(parsed["arsTotal"], "$16.999,00")
        self.assertEqual(parsed["usdTotal"], "U$S0,00")
        self.assertEqual(parsed["minPayment"], "$1.999,00")

    def test_parses_a_mastercard_summary_block(self):
        parsed = bna_bills.parse_statement(MASTERCARD_TEXT, "bna-mastercard")
        self.assertEqual(parsed["dueDate"], "2026-11-25")
        self.assertEqual(parsed["arsTotal"], "$93.999,00")
        self.assertEqual(parsed["usdTotal"], "U$S0,00")
        self.assertEqual(parsed["minPayment"], "$10.999,00")

    def test_rejects_statements_without_a_due_date(self):
        with self.assertRaises(ValueError):
            bna_bills.parse_statement("RESUMEN DE CUENTA\nSIN FECHAS\n", "bna-visa")

    def test_rejects_unknown_card_layouts(self):
        with self.assertRaises(ValueError):
            bna_bills.parse_statement(VISA_TEXT, "bna-mastercard")


class IcsBuilding(unittest.TestCase):
    def test_deterministic_uid_per_statement_month(self):
        self.assertEqual(
            bna_bills.build_uid("bna-mastercard", "2026-12-24"),
            "bill-bna-mastercard-2026-12@cf-bills",
        )
        self.assertEqual(
            bna_bills.build_uid("bna-visa", "2026-12-10"),
            "bill-bna-visa-2026-12@cf-bills",
        )

    def test_vtodo_matches_the_worker_conventions(self):
        ics = bna_bills.build_vtodo_ics(
            "bna-visa",
            {
                "dueDate": "2026-12-24",
                "arsTotal": None,
                "usdTotal": None,
                "minPayment": None,
            },
            now=NOW,
        )["ics"]
        self.assertEqual(
            ics,
            "BEGIN:VCALENDAR\r\n"
            "VERSION:2.0\r\n"
            "PRODID:-//cf-bills-epsilon//Nextcloud CalDAV//EN\r\n"
            "BEGIN:VTODO\r\n"
            "UID:bill-bna-visa-2026-12@cf-bills\r\n"
            "DTSTAMP:20261127T120000Z\r\n"
            "CREATED:20261127T120000Z\r\n"
            "LAST-MODIFIED:20261127T120000Z\r\n"
            "SUMMARY:Pay Banco Nación Visa - Dec 2026\r\n"
            "DESCRIPTION:Due: 2026-12-24\\nParsed via: regex\r\n"
            "DTSTART;VALUE=DATE:20261219\r\n"
            "DUE;VALUE=DATE:20261224\r\n"
            "STATUS:NEEDS-ACTION\r\n"
            "PRIORITY:5\r\n"
            "CATEGORIES:Bills\r\n"
            "BEGIN:VALARM\r\n"
            "ACTION:DISPLAY\r\n"
            "TRIGGER:-P1D\r\n"
            "DESCRIPTION:Pay Banco Nación Visa - Dec 2026\r\n"
            "END:VALARM\r\n"
            "END:VTODO\r\n"
            "END:VCALENDAR\r\n",
        )

    def test_escapes_description_fields_and_folds_long_lines(self):
        ics = bna_bills.build_vtodo_ics(
            "bna-mastercard",
            {
                "dueDate": "2026-12-24",
                "arsTotal": "$191.291,52",
                "usdTotal": "U$S79,95",
                "minPayment": "$500,00",
            },
            now=NOW,
            subject="Resumen",
        )["ics"]
        unfolded = ics.replace("\r\n ", "")
        self.assertIn("ARS: $191.291\\,52", unfolded)
        self.assertIn("USD: U$S79\\,95", unfolded)
        self.assertIn("Min payment: $500\\,00", unfolded)
        self.assertIn("Email subject: Resumen", unfolded)
        self.assertEqual(bna_bills.escape_ics_text("a;b,c\nd"), "a\\;b\\,c\\nd")
        for line in ics.split("\r\n"):
            self.assertLessEqual(len(line.encode("utf-8")), 75 + 3)
        folded = bna_bills.fold_ics_line("UID:" + "ó" * 60)
        self.assertEqual(len(folded.split("\r\n ")), 2)


if __name__ == "__main__":
    unittest.main()
