"""Authenticated BNA credit-card statement webhook: decrypt PDF, push CalDAV VTODO.

Receives the raw statement email (message/rfc822) or a raw PDF from
cf-bills-worker, decrypts it with native `pdftotext -upw`, extracts the due
date and totals deterministically, and PUTs an idempotent RFC 5545 VTODO to
the tab.digital Nextcloud CalDAV calendar. No local state: idempotency comes
from the deterministic VTODO UID.
"""

import argparse
import base64
import datetime
import email
import email.policy
import hmac
import json
import os
import re
from email.parser import BytesParser
from http.server import BaseHTTPRequestHandler, HTTPServer
import subprocess
import sys
import tempfile
import urllib.parse
import urllib.request

MAX_BODY = 12 * 1024 * 1024
LEAD_DAYS = 5
MONTH_NAMES = [
    "Jan",
    "Feb",
    "Mar",
    "Apr",
    "May",
    "Jun",
    "Jul",
    "Aug",
    "Sep",
    "Oct",
    "Nov",
    "Dec",
]
BILLERS = {
    "bna-mastercard": "Banco Nación Mastercard",
    "bna-visa": "Banco Nación Visa",
}

# BNA resumen layouts, validated against the six historical statements
# (one Mastercard 2026-11, five Visa 2026-03..2026-10) decrypted with
# pdftotext -upw. pdftotext (default mode) puts labels and values on
# separate lines, so patterns run over whitespace-flattened text. Committed
# fixtures use redacted balances with the same shape.
MONTHS = {
    "jan": 1,
    "ene": 1,
    "feb": 2,
    "mar": 3,
    "apr": 4,
    "abr": 4,
    "may": 5,
    "jun": 6,
    "jul": 7,
    "aug": 8,
    "ago": 8,
    "sep": 9,
    "oct": 10,
    "nov": 11,
    "dec": 12,
    "dic": 12,
}
STATEMENT_PATTERNS = {
    # Visa: top summary block "VENCIMIENTO / SALDO $ / <date> / <ars> /
    # SUC: ... / SALDO U$S / <usd> / PAGO MIN. $ / <min>"
    "bna-visa": {
        "due": r"VENCIMIENTO\s+SALDO \$\s+(\d{1,2}[ ][A-Za-z]{3}[ ]\d{2,4})",
        "ars": r"SALDO \$\s+\d{1,2}[ ][A-Za-z]{3}[ ]\d{2,4}\s+([\d.,]+)",
        "usd": r"SALDO U\$S\s+([\d.,]+)",
        "min": r"PAGO MIN\. \$\s+([\d.,]+)",
    },
    # Mastercard: "Vencimiento actual : 25-Nov-26 / Saldo Actual: $
    # 93.399,12 / Pago Minimo: $ 10.340,00"; USD comes from the consolidated
    # row "SALDO ACTUAL <ars> <usd>".
    "bna-mastercard": {
        "due": r"Vencimiento actual\s*:\s*(\d{1,2}-[A-Za-z]{3}-\d{2,4})",
        "ars": r"Saldo Actual:\s*\$\s*([\d.,]+)",
        "usd": r"SALDO ACTUAL\s+[\d.,]+\s+([\d.,]+)",
        "min": r"Pago Minimo:\s*\$\s*([\d.,]+)",
    },
}


def parse_statement_date(raw):
    """Convert a BNA 'DD-Mon-YY' or 'DD Mon YY' date to YYYY-MM-DD.

    Month tokens mix English and Spanish abbreviations (Ago, Dic) in the
    real statements.
    """
    match = re.fullmatch(r"(\d{1,2})[ -]([A-Za-z]{3})[ -](\d{2}|\d{4})", raw.strip())
    if not match:
        return None
    day = int(match[1])
    month = MONTHS.get(match[2].lower())
    year = int(match[3])
    if len(match[3]) == 2:
        year += 2000
    if month is None:
        return None
    try:
        datetime.date(year, month, day)
    except ValueError:
        return None
    return f"{year:04d}-{month:02d}-{day:02d}"


def parse_statement(text, biller_slug):
    """Extract due date and totals from decrypted BNA statement text."""
    patterns = STATEMENT_PATTERNS[biller_slug]
    flat = " ".join(text.split())
    fields = {}
    for key, pattern in patterns.items():
        match = re.search(pattern, flat, re.IGNORECASE)
        if not match:
            raise ValueError(f"statement text has no {key}")
        fields[key] = match[1]
    due_date = parse_statement_date(fields["due"])
    if due_date is None:
        raise ValueError("statement has an invalid due date")
    totals = {}
    for key in ("ars", "usd", "min"):
        value = fields.get(key)
        if value is None or not re.fullmatch(r"[\d.,]+", value):
            raise ValueError(f"statement has an invalid {key} total")
        totals[key] = value
    return {
        "dueDate": due_date,
        "arsTotal": "$" + totals["ars"],
        "usdTotal": "U$S" + totals["usd"],
        "minPayment": "$" + totals["min"],
    }


def subtract_days_iso(iso_date, days):
    date = datetime.date.fromisoformat(iso_date)
    return (date - datetime.timedelta(days=max(0, days))).isoformat()


def escape_ics_text(text):
    return (
        text.replace("\\", "\\\\")
        .replace(";", "\\;")
        .replace(",", "\\,")
        .replace("\r\n", "\\n")
        .replace("\n", "\\n")
    )


def fold_ics_line(line):
    """Fold at 75 UTF-8 bytes the same way the worker's foldIcsLine does."""
    if len(line.encode("utf-8")) <= 75:
        return line
    chunks = []
    chunk = []
    chunk_bytes = 0
    for character in line:
        character_bytes = len(character.encode("utf-8"))
        if chunk_bytes + character_bytes > 74:
            chunks.append("".join(chunk))
            chunk = []
            chunk_bytes = 0
        chunk.append(character)
        chunk_bytes += character_bytes
    chunks.append("".join(chunk))
    return "\r\n ".join(chunks)


def build_uid(biller_slug, due_date):
    return f"bill-{biller_slug}-{due_date[:7]}@cf-bills"


def build_vtodo_ics(
    biller_slug,
    parsed,
    now=None,
    subject="",
    lead_days=LEAD_DAYS,
):
    """Mirror the worker's buildVtodoIcs so both billers stay one family."""
    now = now or datetime.datetime.now(datetime.timezone.utc)
    due_date = parsed["dueDate"]
    uid = build_uid(biller_slug, due_date)
    year, month = due_date.split("-")[:2]
    month_label = MONTH_NAMES[int(month) - 1] if month.isdigit() else month
    summary = f"Pay {BILLERS[biller_slug]} - {month_label} {year}"

    description = [f"Due: {due_date}"]
    if parsed.get("arsTotal"):
        description.append(f"ARS: {parsed['arsTotal']}")
    if parsed.get("usdTotal"):
        description.append(f"USD: {parsed['usdTotal']}")
    if parsed.get("minPayment"):
        description.append(f"Min payment: {parsed['minPayment']}")
    if subject:
        description.append(f"Email subject: {subject}")
    description.append("Parsed via: regex")

    timestamp = now.strftime("%Y%m%dT%H%M%SZ")
    start_date = subtract_days_iso(due_date, lead_days).replace("-", "")
    lines = [
        "BEGIN:VCALENDAR",
        "VERSION:2.0",
        "PRODID:-//cf-bills-epsilon//Nextcloud CalDAV//EN",
        "BEGIN:VTODO",
        f"UID:{uid}",
        f"DTSTAMP:{timestamp}",
        f"CREATED:{timestamp}",
        f"LAST-MODIFIED:{timestamp}",
        f"SUMMARY:{escape_ics_text(summary)}",
        f"DESCRIPTION:{escape_ics_text(chr(10).join(description))}",
        f"DTSTART;VALUE=DATE:{start_date}",
        f"DUE;VALUE=DATE:{due_date.replace('-', '')}",
        "STATUS:NEEDS-ACTION",
        "PRIORITY:5",
        "CATEGORIES:Bills",
        "BEGIN:VALARM",
        "ACTION:DISPLAY",
        "TRIGGER:-P1D",
        f"DESCRIPTION:{escape_ics_text(summary)}",
        "END:VALARM",
        "END:VTODO",
        "END:VCALENDAR",
    ]
    return {
        "uid": uid,
        "ics": "\r\n".join(fold_ics_line(line) for line in lines) + "\r\n",
    }


def put_vtodo_to_caldav(caldav_url, username, app_password, uid, ics):
    """PUT the VTODO to Nextcloud; deterministic UID makes this idempotent."""
    base = caldav_url.rstrip("/")
    url = f"{base}/{urllib.parse.quote(uid, safe='')}.ics"
    auth = base64.b64encode(f"{username}:{app_password}".encode()).decode()
    request = urllib.request.Request(
        url,
        data=ics.encode("utf-8"),
        method="PUT",
        headers={
            "Authorization": f"Basic {auth}",
            "Content-Type": "text/calendar; charset=utf-8",
            "User-Agent": "cf-bills-epsilon/1.0",
        },
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        if response.status not in (200, 201, 204):
            raise OSError(f"CalDAV PUT {response.status}")
    return url


def extract_pdf_bytes(raw_email):
    """Find the largest PDF attachment in a raw MIME statement email."""
    message = BytesParser(policy=email.policy.default).parsebytes(raw_email)
    pdfs = []
    for part in message.walk():
        if part.is_multipart():
            continue
        filename = part.get_filename() or ""
        if part.get_content_type() == "application/pdf" or filename.lower().endswith(
            ".pdf"
        ):
            payload = part.get_payload(decode=True)
            if payload:
                pdfs.append(payload)
    if not pdfs:
        raise ValueError("statement email has no pdf attachment")
    return max(pdfs, key=len)


def pdf_to_text(pdf_bytes, password, pdftotext_bin):
    """Decrypt the statement PDF with native pdftotext -upw on tmpfs.

    The password is passed as an argv element because pdftotext offers no
    stdin/fd channel for it; the service runs under its own uid with
    PrivateTmp on a tmpfs root, and the process is short-lived.
    """
    with tempfile.TemporaryDirectory(prefix="bna-bills-") as directory:
        pdf_path = os.path.join(directory, "statement.pdf")
        text_path = os.path.join(directory, "statement.txt")
        with open(pdf_path, "wb") as stream:
            stream.write(pdf_bytes)
            os.chmod(stream.name, 0o600)
        try:
            subprocess.run(
                [pdftotext_bin, "-upw", password, pdf_path, text_path],
                check=True,
                timeout=60,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        except subprocess.CalledProcessError:
            raise ValueError("pdftotext could not decrypt or decode the statement")
        except subprocess.TimeoutExpired:
            raise ValueError("pdftotext timed out on the statement")
        with open(text_path, "rb") as stream:
            return stream.read().decode("utf-8", "replace")


def process_request(content_type, headers, body, credentials, pdftotext_bin):
    """Pure request pipeline: returns (status, json_payload)."""
    biller = headers.get("X-Biller", "")
    if biller not in BILLERS:
        raise ValueError("unknown or missing X-Biller metadata")
    subject = headers.get("X-Subject", "").replace("\r", " ").replace("\n", " ")
    if content_type == "application/pdf":
        pdf_bytes = body
    elif content_type.startswith("message/rfc822"):
        pdf_bytes = extract_pdf_bytes(body)
    else:
        raise ValueError("unsupported content type")
    text = pdf_to_text(pdf_bytes, credentials["pdf_password"], pdftotext_bin)
    parsed = parse_statement(text, biller)
    ics = build_vtodo_ics(biller, parsed, subject=subject)
    put_vtodo_to_caldav(
        credentials["caldav_url"],
        credentials["caldav_user"],
        credentials["caldav_password"],
        ics["uid"],
        ics["ics"],
    )
    return 202, {
        "uid": ics["uid"],
        "biller": biller,
        "dueDate": parsed["dueDate"],
        "arsTotal": parsed.get("arsTotal"),
        "usdTotal": parsed.get("usdTotal"),
    }


class Handler(BaseHTTPRequestHandler):
    credentials = None
    pdftotext_bin = "pdftotext"

    def setup(self):
        self.request.settimeout(60)
        super().setup()

    def reply(self, code, payload=None):
        body = b"" if payload is None else json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if body:
            self.wfile.write(body)

    def do_POST(self):
        if self.path != "/hooks/bna-bills":
            return self.reply(404)
        token = self.credentials["token"]
        if len(token) < 32 or not hmac.compare_digest(
            self.headers.get("Authorization", ""), "Bearer " + token
        ):
            return self.reply(401)
        try:
            if self.headers.get("Transfer-Encoding"):
                return self.reply(400)
            length = int(self.headers.get("Content-Length", ""))
            if not 0 < length <= MAX_BODY:
                return self.reply(413)
            content_type = self.headers.get("Content-Type", "")
            body = self.rfile.read(length)
            status, payload = process_request(
                content_type, self.headers, body, self.credentials, self.pdftotext_bin
            )
        except ValueError as error:
            print(f"bna-bills: rejected: {error}", flush=True)
            return self.reply(422)
        except OSError:
            print("bna-bills: upstream error", flush=True)
            return self.reply(503)
        print(f"bna-bills: pushed {payload['uid']}", flush=True)
        self.reply(status, payload)

    def log_message(self, *_):
        pass


def load_credentials(required):
    credentials = {}
    for name, key in required:
        value = os.environ.get(name, "")
        if not value:
            print(f"bna-bills: missing required environment: {name}", file=sys.stderr)
            sys.exit(1)
        credentials[key] = value
    return credentials


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=3997)
    parser.add_argument("--pdftotext", default="pdftotext")
    args = parser.parse_args()
    os.umask(0o077)
    Handler.credentials = load_credentials(
        [
            ("BNA_WEBHOOK_TOKEN", "token"),
            ("BNA_PDF_PASSWORD", "pdf_password"),
            ("NEXTCLOUD_CALDAV_URL", "caldav_url"),
            ("NEXTCLOUD_USER", "caldav_user"),
            ("NEXTCLOUD_APP_PASSWORD", "caldav_password"),
        ]
    )
    Handler.pdftotext_bin = args.pdftotext
    HTTPServer(("127.0.0.1", args.port), Handler).serve_forever()


if __name__ == "__main__":
    main()
