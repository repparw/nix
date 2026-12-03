"""Create a missing bill reminder for a readable, categorized statement."""
import base64
import sqlite3
import re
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


def reminder_from_statement(engine, slug, statement):
    if slug in engine.BILLERS:
        parsed = engine.parse_statement(statement, slug)
        return engine.build_vtodo_ics(slug, parsed)
    if slug != "bapro-visa":
        raise ValueError(f"No validated statement layout for {slug}")
    match = PROVINCIA_VISA_TOTALS.search(statement)
    if not match:
        raise ValueError("Banco Provincia Visa statement summary could not be read")
    raw_due, ars, usd, _minimum = match.groups()
    due = engine.parse_statement_date(raw_due)
    if due is None:
        raise ValueError("Invalid Banco Provincia Visa due date")
    usd = usd.removesuffix(",00")
    summary = f"Banco Provincia Visa - {ars}ars"
    if usd and usd != "-,--" and usd != "0":
        summary += f"+{usd}usd"
    uid = engine.build_uid(slug, due)
    timestamp = engine.datetime.datetime.now(engine.datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    title = engine.escape_ics_text(summary)
    lines = [
        "BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//epsilon//Bill Reminders//EN",
        "BEGIN:VTODO", f"UID:{uid}", f"DTSTAMP:{timestamp}", f"CREATED:{timestamp}",
        f"LAST-MODIFIED:{timestamp}", f"SUMMARY:{title}",
        f"DUE;VALUE=DATE:{due.replace('-', '')}", "STATUS:NEEDS-ACTION",
        "PRIORITY:5", "CATEGORIES:Bills",
    ]
    for offset in ("-P1D", "PT0S"):
        lines.extend(["BEGIN:VALARM", "ACTION:DISPLAY", f"TRIGGER;RELATED=END:{offset}",
                      f"DESCRIPTION:{title}", "END:VALARM"])
    lines.extend(["END:VTODO", "END:VCALENDAR", ""])
    return {"uid": uid, "ics": "\r\n".join(map(engine.fold_ics_line, lines))}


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
    for statement in json.load(sys.stdin):
        try:
            if "error" in statement:
                raise ValueError(statement["error"])
            reminder = reminder_from_statement(engine, statement["slug"], statement["text"])
            if arguments.write:
                if ledger.execute("SELECT 1 FROM delivered WHERE uid = ?", (reminder["uid"],)).fetchone():
                    continue
                created = create_missing_reminder(
                    os.environ["NEXTCLOUD_CALDAV_URL"], os.environ["NEXTCLOUD_USER"],
                    os.environ["NEXTCLOUD_APP_PASSWORD"], reminder,
                )
                outcome = "created" if created else "already exists"
                with ledger:
                    ledger.execute("INSERT OR IGNORE INTO delivered VALUES (?)", (reminder["uid"],))
            else:
                outcome = "validated"
            print(f"Document {statement['id']}: {reminder['uid']} {outcome}")
        except (ValueError, OSError) as error:
            failures += 1
            print(f"Document {statement['id']}: {error}", file=sys.stderr)
    if failures:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
