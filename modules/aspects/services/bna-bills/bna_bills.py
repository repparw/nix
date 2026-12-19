"""Banco Nación credit-card statement parser and shared RFC 5545 VTODO helpers."""

import datetime
import re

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


def build_vtodo(
    uid,
    summary,
    due_date,
    *,
    description=None,
    start_date=None,
    alarm_triggers=("-P1D", "PT0S"),
    alarm_related_end=True,
    prodid="-//epsilon//Bill Reminders//EN",
    now=None,
):
    """Assemble an RFC 5545 VCALENDAR/VTODO reminder with line folding."""
    now = now or datetime.datetime.now(datetime.timezone.utc)
    timestamp = now.strftime("%Y%m%dT%H%M%SZ")
    escaped_summary = escape_ics_text(summary)
    lines = [
        "BEGIN:VCALENDAR",
        "VERSION:2.0",
        f"PRODID:{prodid}",
        "BEGIN:VTODO",
        f"UID:{uid}",
        f"DTSTAMP:{timestamp}",
        f"CREATED:{timestamp}",
        f"LAST-MODIFIED:{timestamp}",
        f"SUMMARY:{escaped_summary}",
    ]
    if description:
        lines.append(f"DESCRIPTION:{escape_ics_text(description)}")
    if start_date:
        lines.append(f"DTSTART;VALUE=DATE:{start_date.replace('-', '')}")
    lines.extend(
        [
            f"DUE;VALUE=DATE:{due_date.replace('-', '')}",
            "STATUS:NEEDS-ACTION",
            "PRIORITY:5",
            "CATEGORIES:Bills",
        ]
    )
    trigger_prefix = "TRIGGER;RELATED=END:" if alarm_related_end else "TRIGGER:"
    for trigger in alarm_triggers:
        lines.extend(
            [
                "BEGIN:VALARM",
                "ACTION:DISPLAY",
                f"{trigger_prefix}{trigger}",
                f"DESCRIPTION:{escaped_summary}",
                "END:VALARM",
            ]
        )
    lines.extend(["END:VTODO", "END:VCALENDAR"])
    return {
        "uid": uid,
        "ics": "\r\n".join(fold_ics_line(line) for line in lines) + "\r\n",
    }


def build_vtodo_ics(
    biller_slug,
    parsed,
    now=None,
    subject="",
    lead_days=LEAD_DAYS,
):
    """Build a VTODO reminder for a parsed Banco Nación credit card statement."""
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

    return build_vtodo(
        uid,
        summary,
        due_date,
        description="\n".join(description),
        start_date=subtract_days_iso(due_date, lead_days),
        alarm_triggers=("-P1D",),
        alarm_related_end=False,
        prodid="-//cf-bills-epsilon//Nextcloud CalDAV//EN",
        now=now,
    )
