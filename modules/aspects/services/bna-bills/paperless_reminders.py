"""Create a missing bill reminder for a readable, categorized statement."""
import base64
import datetime as dt
import re
import sqlite3
from urllib.error import HTTPError
from urllib.parse import quote
from urllib.request import Request, urlopen

AMOUNT = r"(?:\d{1,3}(?:\.\d{3})+|\d+),\d{2}"
PROVINCIA_VISA_TOTALS = re.compile(
    rf"VENCIMIENTO\s+SALDO\s+\$\s+SALDO\s+U\$S\s+PAGO\s+MIN\.\$\s+PAGO\s+MIN\.U\$S"
    rf"[^\S\n]*\n[^\n]*?\b(\d{{1,2}} [A-Za-z]{{3}} \d{{2,4}})\s+"
    rf"({AMOUNT})\s+({AMOUNT}|-,--)\s+({AMOUNT}|-,--)",
    re.IGNORECASE,
)


REVIEW_REASONS = {
    "missing-pdf": "Expected statement PDF missing",
    "unreadable-import": "Paperless statement did not become readable",
    "import-not-completed": "Paperless import did not complete",
    "unrecognized-layout": "Statement totals or due date could not be verified",
}


def provincia_email(body):
    date = re.search(r"Vencimiento\s*:\s*(\d{1,2})/(\d{1,2})/(\d{4}|\d{2})\b", body, re.I)
    if date is None:
        raise ValueError("Missing Banco Provincia due date")
    day, month, year = map(int, date.groups())
    due = dt.date(year + (2000 if len(date[3]) == 2 else 0), month, day).isoformat()
    ars = re.search(rf"Saldo\s+en\s+Pesos\s*:\s*(\$?\s*{AMOUNT})", body, re.I)
    usd = re.search(rf"Saldo\s+en\s+D[oó]lares\s*:\s*(?:U\$S|USD)\s*({AMOUNT})", body, re.I)
    if not (ars or usd):
        raise ValueError("Missing Banco Provincia balances")
    return due, re.sub(r"\s+", "", ars[1]) if ars else None, usd[1] if usd else None


def reminder_from_statement(engine, slug, statement):
    if slug in engine.BILLERS:
        parsed = engine.parse_statement(statement, slug)
        return engine.build_vtodo_ics(slug, parsed)
    if slug == "bapro-visa" and (match := PROVINCIA_VISA_TOTALS.search(statement)):
        raw_due, ars, usd, _minimum = match.groups()
        due = engine.parse_statement_date(raw_due)
        if due is None:
            raise ValueError("Invalid Banco Provincia Visa due date")
        brand = "Visa"
    elif slug in {"bapro-mastercard", "bapro-visa"}:
        due, ars, usd = provincia_email(statement)
        brand = "Mastercard" if slug == "bapro-mastercard" else "Visa"
    else:
        raise ValueError(f"No validated statement layout for {slug}")
    amounts = [f"{ars}ars"] if ars else []
    if usd and usd != "-,--":
        amounts.append(f"{usd.removesuffix(',00')}usd")
    summary = f"Banco Provincia {brand} - {'+'.join(amounts)}"
    return task(engine, engine.build_uid(slug, due), summary, due)


def task(engine, uid, summary, due, description=None):
    timestamp = engine.datetime.datetime.now(engine.datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    title = engine.escape_ics_text(summary)
    lines = [
        "BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//epsilon//Bill Reminders//EN",
        "BEGIN:VTODO", f"UID:{uid}", f"DTSTAMP:{timestamp}", f"CREATED:{timestamp}",
        f"LAST-MODIFIED:{timestamp}", f"SUMMARY:{title}",
        f"DUE;VALUE=DATE:{due.replace('-', '')}", "STATUS:NEEDS-ACTION",
        "PRIORITY:5", "CATEGORIES:Bills",
    ]
    if description:
        lines.append(f"DESCRIPTION:{engine.escape_ics_text(description)}")
    for offset in ("PT0S",) if description else ("-P1D", "PT0S"):
        lines.extend(["BEGIN:VALARM", "ACTION:DISPLAY", f"TRIGGER;RELATED=END:{offset}",
                      f"DESCRIPTION:{title}", "END:VALARM"])
    lines.extend(["END:VTODO", "END:VCALENDAR", ""])
    return {"uid": uid, "ics": "\r\n".join(map(engine.fold_ics_line, lines))}


def review_task(engine, statement, reason):
    source = re.fullmatch(r"mail-([0-9a-f]+)", statement["id"])
    if source is None:
        raise ValueError("Review requires a stable Gmail message ID")
    message_id = source[1]
    received = dt.date.fromisoformat(statement["received_date"]).isoformat()
    return task(
        engine, f"bill-review-{message_id}-{reason}@epsilon",
        "Review bank statement", received,
        f"{REVIEW_REASONS[reason]}\nhttps://mail.google.com/mail/u/0/#all/{message_id}",
    )


def decide(engine, statement):
    if reason := statement.get("reason"):
        return review_task(engine, statement, reason), True
    try:
        return reminder_from_statement(engine, statement["slug"], statement["text"]), False
    except ValueError:
        if "received_date" not in statement:
            raise
        return review_task(engine, statement, "unrecognized-layout"), True


def create_missing_reminder(calendar, username, password, reminder, open_url=urlopen):
    url = f"{calendar.rstrip('/')}/{quote(reminder['uid'], safe='')}.ics"
    auth = base64.b64encode(f"{username}:{password}".encode()).decode()
    request = Request(
        url, data=reminder["ics"].encode(), method="PUT",
        headers={
            "Authorization": f"Basic {auth}",
            "Content-Type": "text/calendar; charset=utf-8",
            "If-None-Match": "*",
            "User-Agent": "cf-bills-epsilon/1.0",
        },
    )
    try:
        with open_url(request, timeout=30) as response:
            if response.status != 201:
                raise OSError(f"Unexpected CalDAV create response {response.status}")
    except HTTPError as error:
        error.close()
        if error.code != 412:
            raise
        return False
    return True


def main():
    import argparse
    import importlib.util
    import json
    import os
    import sys

    cli = argparse.ArgumentParser()
    cli.add_argument("engine", help="Path to epsilon's Banco Nación statement parser")
    cli.add_argument("--write", action="store_true")
    cli.add_argument("--ledger", help="SQLite ledger of delivered reminder IDs")
    cli.add_argument("--archive-ready", action="store_true")
    arguments = cli.parse_args()
    if arguments.write and not arguments.ledger:
        cli.error("--write requires --ledger")
    ledger = sqlite3.connect(arguments.ledger) if arguments.write else None
    if ledger is not None:
        ledger.execute("CREATE TABLE IF NOT EXISTS delivered (uid TEXT PRIMARY KEY)")
    spec = importlib.util.spec_from_file_location("bna_bills", arguments.engine)
    engine = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(engine)
    failures = 0
    ready = []
    for statement in json.load(sys.stdin):
        review = bool(statement.get("reason"))
        try:
            reminder, review = decide(engine, statement)
            if arguments.write:
                if ledger.execute("SELECT 1 FROM delivered WHERE uid = ?", (reminder["uid"],)).fetchone():
                    if not review and "mail_uid" in statement:
                        ready.append({key: statement[key] for key in ("mail_uid", "document_id")})
                    continue
                created = create_missing_reminder(
                    os.environ["NEXTCLOUD_CALDAV_URL"], os.environ["NEXTCLOUD_USER"],
                    os.environ["NEXTCLOUD_APP_PASSWORD"], reminder,
                )
                outcome = "created" if created else "already exists"
                with ledger:
                    ledger.execute("INSERT OR IGNORE INTO delivered VALUES (?)", (reminder["uid"],))
                if not review and "mail_uid" in statement:
                    ready.append({key: statement[key] for key in ("mail_uid", "document_id")})
            else:
                outcome = "validated"
            print(f"{statement['id']}: {reminder['uid']} {outcome}", file=sys.stderr if arguments.archive_ready else sys.stdout)
        except (ValueError, OSError) as error:
            failures += 1
            kind = "Manual review delivery" if review else "Reminder delivery"
            print(f"{kind} failed for {statement['id']}: {error}", file=sys.stderr)
    if arguments.archive_ready:
        print(json.dumps(ready))
    if failures:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
