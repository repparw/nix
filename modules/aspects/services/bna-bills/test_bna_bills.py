"""Offline tests for the BNA statement webhook.

The statement fixtures are synthetic: they exercise the regex table and the
pdftotext/CalDAV plumbing, but the regex table itself must still be validated
against real decrypted BNA statements before Gmail forwarding is enabled.
"""

import base64
import datetime
import importlib.util
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request

spec = importlib.util.spec_from_file_location("bna_bills", sys.argv.pop(1))
bna_bills = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bna_bills)

PDFTOTEXT = shutil.which("pdftotext")
QPDF = shutil.which("qpdf")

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

CREDENTIALS = {
    "token": "q" * 48,
    "pdf_password": "testpass",
    "caldav_url": "https://cloud.example/remote.php/dav/calendars/user/personal",
    "caldav_user": "user@example.com",
    "caldav_password": "app-password",
}

NOW = datetime.datetime(2026, 11, 27, 12, 0, 0, tzinfo=datetime.timezone.utc)


def minimal_pdf(lines):
    """A single-page PDF whose extracted text is exactly the given lines."""
    stream_ops = []
    y = 720
    for line in lines:
        escaped = line.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)")
        stream_ops.append(f"BT /F1 18 Tf 72 {y} Td ({escaped}) Tj ET")
        y -= 24
    stream = "\n".join(stream_ops)
    objects = [
        "<</Type/Catalog/Pages 2 0 R>>",
        "<</Type/Pages/Kids[3 0 R]/Count 1>>",
        "<</Type/Page/Parent 2 0 R/MediaBox[0 0 612 792]/Contents 4 0 R"
        "/Resources<</Font<</F1 5 0 R>>>>>>",
        f"<</Length {len(stream)}>>\nstream\n{stream}\nendstream",
        "<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>",
    ]
    document = "%PDF-1.4\n"
    offsets = []
    for index, body in enumerate(objects, start=1):
        offsets.append(len(document.encode("latin-1")))
        document += f"{index} 0 obj\n{body}\nendobj\n"
    xref_position = len(document.encode("latin-1"))
    document += f"xref\n0 {len(objects) + 1}\n0000000000 65535 f \n"
    for offset in offsets:
        document += f"{offset:010d} 00000 n \n"
    document += (
        f"trailer\n<</Size {len(objects) + 1}/Root 1 0 R>>\n"
        f"startxref\n{xref_position}\n%%EOF\n"
    )
    return document.encode("latin-1")


def encrypted_pdf(lines, user_password):
    """RC4-128 R3-encrypted statement PDF, like the real BNA statements."""
    with tempfile.TemporaryDirectory() as directory:
        plain = Path(directory) / "plain.pdf"
        encrypted = Path(directory) / "encrypted.pdf"
        plain.write_bytes(minimal_pdf(lines))
        subprocess.run(
            # --allow-weak-crypto: the real statements are RC4-128 (V=2/R=3).
            [
                QPDF,
                "--allow-weak-crypto",
                "--encrypt",
                user_password,
                "ownerpass",
                "128",
                "--",
                str(plain),
                str(encrypted),
            ],
            check=True,
            timeout=60,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        return encrypted.read_bytes()


def free_port():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


def serve_stub_caldav(recorder):
    class Stub(BaseHTTPRequestHandler):
        def do_PUT(self):
            recorder["path"] = self.path
            recorder["authorization"] = self.headers.get("Authorization")
            recorder["content_type"] = self.headers.get("Content-Type")
            recorder["user_agent"] = self.headers.get("User-Agent")
            recorder["body"] = self.rfile.read(
                int(self.headers.get("Content-Length", "0"))
            )
            self.send_response(201)
            self.send_header("Content-Length", "0")
            self.end_headers()

        def log_message(self, *_):
            pass

    port = free_port()
    server = HTTPServer(("127.0.0.1", port), Stub)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    recorder["server"] = server
    recorder["url"] = f"http://127.0.0.1:{port}/remote.php/dav/calendars/user/personal"
    return recorder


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


class MimeExtraction(unittest.TestCase):
    def test_picks_the_pdf_attachment_from_a_forwarded_statement(self):
        pdf = minimal_pdf(["PRIMER VENCIMIENTO 24/12/2026"])
        raw = (
            "From: Ulises <ubritos@gmail.com>\r\n"
            "MIME-Version: 1.0\r\n"
            "Content-Type: multipart/mixed; boundary=forwarded\r\n"
            "\r\n"
            "--forwarded\r\n"
            "Content-Type: text/plain\r\n"
            "\r\n"
            "---------- Forwarded message ---------\r\n"
            "From: MCNA <MCNA@mailing.bna.com.ar>\r\n"
            "--forwarded\r\n"
            "Content-Type: image/png\r\n"
            "Content-Transfer-Encoding: base64\r\n"
            "\r\n" + base64.b64encode(b"tiny").decode() + "\r\n"
            "--forwarded\r\n"
            'Content-Type: application/pdf; name="resumen.pdf"\r\n'
            'Content-Disposition: attachment; filename="resumen.pdf"\r\n'
            "Content-Transfer-Encoding: base64\r\n"
            "\r\n" + base64.b64encode(pdf).decode() + "\r\n"
            "--forwarded--\r\n"
        ).encode()
        self.assertEqual(bna_bills.extract_pdf_bytes(raw), pdf)


class CalDavPush(unittest.TestCase):
    def test_puts_the_vtodo_to_the_deterministic_url(self):
        recorder = serve_stub_caldav({})
        ics = bna_bills.build_vtodo_ics(
            "bna-visa",
            {
                "dueDate": "2026-12-24",
                "arsTotal": None,
                "usdTotal": None,
                "minPayment": None,
            },
            now=NOW,
        )
        try:
            url = bna_bills.put_vtodo_to_caldav(
                recorder["url"],
                "user@example.com",
                "app-password",
                ics["uid"],
                ics["ics"],
            )
            self.assertEqual(
                url,
                recorder["url"] + "/bill-bna-visa-2026-12%40cf-bills.ics",
            )
        finally:
            recorder["server"].shutdown()
        self.assertEqual(
            recorder["path"],
            "/remote.php/dav/calendars/user/personal/bill-bna-visa-2026-12%40cf-bills.ics",
        )
        self.assertEqual(
            recorder["authorization"],
            "Basic " + base64.b64encode(b"user@example.com:app-password").decode(),
        )
        self.assertEqual(recorder["content_type"], "text/calendar; charset=utf-8")
        self.assertEqual(recorder["user_agent"], "cf-bills-epsilon/1.0")
        self.assertEqual(recorder["body"].decode(), ics["ics"])


class RequestPipeline(unittest.TestCase):
    @unittest.skipUnless(PDFTOTEXT and QPDF, "pdftotext and qpdf required")
    def test_end_to_end_from_encrypted_pdf_to_caldav_push(self):
        pdf = encrypted_pdf(VISA_TEXT.split("\n"), "testpass")
        recorder = serve_stub_caldav({})
        credentials = dict(CREDENTIALS, caldav_url=recorder["url"])
        headers = {"X-Biller": "bna-visa", "X-Subject": "Resumen Visa"}
        try:
            status, payload = bna_bills.process_request(
                "application/pdf", headers, pdf, credentials, PDFTOTEXT
            )
        finally:
            recorder["server"].shutdown()
        self.assertEqual(status, 202)
        self.assertEqual(
            payload,
            {
                "uid": "bill-bna-visa-2026-10@cf-bills",
                "biller": "bna-visa",
                "dueDate": "2026-10-14",
                "arsTotal": "$16.999,00",
                "usdTotal": "U$S0,00",
            },
        )
        self.assertEqual(
            recorder["path"],
            "/remote.php/dav/calendars/user/personal/bill-bna-visa-2026-10%40cf-bills.ics",
        )
        self.assertIn(b"CATEGORIES:Bills", recorder["body"])

    @unittest.skipUnless(PDFTOTEXT and QPDF, "pdftotext and qpdf required")
    def test_rejects_a_wrong_pdf_password(self):
        pdf = encrypted_pdf(["PRIMER VENCIMIENTO 24/12/2026"], "other-password")
        with self.assertRaises(ValueError):
            bna_bills.process_request(
                "application/pdf",
                {"X-Biller": "bna-visa"},
                pdf,
                CREDENTIALS,
                PDFTOTEXT,
            )

    def test_rejects_unknown_billers_and_bad_content_types(self):
        with self.assertRaises(ValueError):
            bna_bills.process_request(
                "application/pdf",
                {"X-Biller": "bapro-visa"},
                b"%PDF",
                CREDENTIALS,
                "pdftotext",
            )
        with self.assertRaises(ValueError):
            bna_bills.process_request(
                "text/html",
                {"X-Biller": "bna-visa"},
                b"<html/>",
                CREDENTIALS,
                "pdftotext",
            )


class HttpAuth(unittest.TestCase):
    def setUp(self):
        bna_bills.Handler.credentials = dict(CREDENTIALS)
        bna_bills.Handler.pdftotext_bin = "pdftotext"
        self.port = free_port()
        self.server = HTTPServer(("127.0.0.1", self.port), bna_bills.Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def tearDown(self):
        self.server.shutdown()

    def post(self, path, headers, body=b""):
        request = urllib.request.Request(
            f"http://127.0.0.1:{self.port}{path}",
            data=body,
            method="POST",
            headers=headers,
        )
        try:
            with urllib.request.urlopen(request, timeout=10) as response:
                return response.status, response.read()
        except urllib.error.HTTPError as error:
            return error.code, error.read()

    def test_requires_the_bearer_token(self):
        status, _ = self.post(
            "/hooks/bna-bills",
            {"Authorization": "Bearer wrong", "X-Biller": "bna-visa"},
        )
        self.assertEqual(status, 401)

    def test_unknown_paths_and_billers(self):
        status, _ = self.post("/hooks/other", {"Authorization": "Bearer " + "q" * 48})
        self.assertEqual(status, 404)
        status, _ = self.post(
            "/hooks/bna-bills",
            {"Authorization": "Bearer " + "q" * 48, "X-Biller": "bapro-visa"},
            b"%PDF",
        )
        self.assertEqual(status, 422)

    def test_rejects_chunked_bodies(self):
        # Send only the headers in one write so the server's immediate 400
        # rejection and socket close cannot race with urllib's multi-write
        # chunked body transmission (which intermittently raises BrokenPipeError).
        request = (
            b"POST /hooks/bna-bills HTTP/1.1\r\n"
            b"Host: 127.0.0.1\r\n"
            + f"Authorization: Bearer {'q' * 48}\r\n".encode()
            + b"Transfer-Encoding: chunked\r\n"
            b"Connection: close\r\n"
            b"\r\n"
        )
        with socket.create_connection(("127.0.0.1", self.port), timeout=10) as conn:
            conn.sendall(request)
            with conn.makefile("rb") as reader:
                status_line = reader.readline()
        parts = status_line.split(b" ", 2)
        self.assertEqual(parts[1] if len(parts) > 1 else b"", b"400", status_line)


if __name__ == "__main__":
    unittest.main()
