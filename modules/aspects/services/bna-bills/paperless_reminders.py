"""Create a missing bill reminder for a readable, categorized statement."""

import base64
import datetime as dt
import re
import sqlite3
from urllib.error import HTTPError
from urllib.parse import quote
from urllib.request import Request, urlopen

import bna_bills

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
    date = re.search(
        r"Vencimiento\s*:\s*(\d{1,2})/(\d{1,2})/(\d{4}|\d{2})\b", body, re.I
    )
    if date is None:
        raise ValueError("Missing Banco Provincia due date")
    day, month, year = map(int, date.groups())
    due = dt.date(year + (2000 if len(date[3]) == 2 else 0), month, day).isoformat()
    ars = re.search(rf"Saldo\s+en\s+Pesos\s*:\s*(\$?\s*{AMOUNT})", body, re.I)
    usd = re.search(
        rf"Saldo\s+en\s+D[oó]lares\s*:\s*(?:U\$S|USD)\s*({AMOUNT})", body, re.I
    )
    if not (ars or usd):
        raise ValueError("Missing Banco Provincia balances")
    return due, re.sub(r"\s+", "", ars[1]) if ars else None, usd[1] if usd else None


def reminder_from_statement(slug, statement):
    if slug in bna_bills.BILLERS:
        parsed = bna_bills.parse_statement(statement, slug)
        return bna_bills.build_vtodo_ics(slug, parsed)
    if slug == "bapro-visa" and (match := PROVINCIA_VISA_TOTALS.search(statement)):
        raw_due, ars, usd, _minimum = match.groups()
        due = bna_bills.parse_statement_date(raw_due)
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
    return bna_bills.build_vtodo(bna_bills.build_uid(slug, due), summary, due)


def review_task(statement, reason):
    source = re.fullmatch(r"mail-([0-9a-f]+)", statement["id"])
    if source is None:
        raise ValueError("Review requires a stable Gmail message ID")
    message_id = source[1]
    received = dt.date.fromisoformat(statement["received_date"]).isoformat()
    return bna_bills.build_vtodo(
        f"bill-review-{message_id}@epsilon",
        "Review bank statement",
        received,
        description=f"{REVIEW_REASONS[reason]}\nhttps://mail.google.com/mail/u/0/#all/{message_id}",
        alarm_triggers=("PT0S",),
    )


def decide(statement):
    if reason := statement.get("reason"):
        return review_task(statement, reason), True
    try:
        return reminder_from_statement(statement["slug"], statement["text"]), False
    except ValueError:
        if "received_date" not in statement:
            raise
        return review_task(statement, "unrecognized-layout"), True


def calendar_request(calendar, username, password, uid, method, data=None):
    url = f"{calendar.rstrip('/')}/{quote(uid, safe='')}.ics"
    auth = base64.b64encode(f"{username}:{password}".encode()).decode()
    return Request(
        url,
        data=data,
        method=method,
        headers={
            "Authorization": f"Basic {auth}",
            "User-Agent": "cf-bills-epsilon/1.0",
        },
    )


def legacy_review_exists(ledger, calendar, username, password, uid):
    prefix = uid.removesuffix("@epsilon")
    old_uids = [f"{prefix}-{reason}@epsilon" for reason in REVIEW_REASONS]
    if any(
        ledger.execute("SELECT 1 FROM delivered WHERE uid = ?", (uid,)).fetchone()
        for uid in old_uids
    ):
        return True
    for old_uid in old_uids:
        request = calendar_request(calendar, username, password, old_uid, "HEAD")
        try:
            with urlopen(request, timeout=30) as response:
                if response.status != 200 or response.url != request.full_url:
                    raise OSError("Unexpected CalDAV review lookup response")
                return True
        except HTTPError as error:
            error.close()
            if error.code != 404:
                raise
    return False


def create_missing_reminder(calendar, username, password, reminder):
    request = calendar_request(
        calendar, username, password, reminder["uid"], "PUT", reminder["ics"].encode()
    )
    request.add_header("Content-Type", "text/calendar; charset=utf-8")
    request.add_header("If-None-Match", "*")
    try:
        with urlopen(request, timeout=30) as response:
            if response.status != 201:
                raise OSError(f"Unexpected CalDAV create response {response.status}")
    except HTTPError as error:
        error.close()
        if error.code != 412:
            raise
        return False
    return True


def deliver(ledger, reminder, review):
    import os

    uid = reminder["uid"]
    if ledger.execute("SELECT 1 FROM delivered WHERE uid = ?", (uid,)).fetchone():
        return None
    calendar = (
        os.environ["NEXTCLOUD_CALDAV_URL"],
        os.environ["NEXTCLOUD_USER"],
        os.environ["NEXTCLOUD_APP_PASSWORD"],
    )
    created = False
    if not review or not legacy_review_exists(ledger, *calendar, uid):
        created = create_missing_reminder(*calendar, reminder)
    with ledger:
        ledger.execute("INSERT OR IGNORE INTO delivered VALUES (?)", (uid,))
    return "created" if created else "already exists"


def main():
    import argparse
    import json
    import sys

    cli = argparse.ArgumentParser()
    cli.add_argument("--write", action="store_true")
    cli.add_argument("--ledger", help="SQLite ledger of delivered reminder IDs")
    cli.add_argument("--archive-ready", action="store_true")
    arguments = cli.parse_args()
    if arguments.write and not arguments.ledger:
        cli.error("--write requires --ledger")
    statements = json.load(sys.stdin)
    ledger = sqlite3.connect(arguments.ledger) if arguments.write else None
    if ledger is not None:
        ledger.execute("CREATE TABLE IF NOT EXISTS delivered (uid TEXT PRIMARY KEY)")
    failures = 0
    ready = []
    for statement in statements:
        review = bool(statement.get("reason"))
        try:
            reminder, review = decide(statement)
            if arguments.write:
                outcome = deliver(ledger, reminder, review)
                if not review and "mail_uid" in statement:
                    ready.append(
                        {key: statement[key] for key in ("mail_uid", "document_id")}
                    )
            else:
                outcome = "validated"
            if outcome:
                output = sys.stderr if arguments.archive_ready else sys.stdout
                print(f"{statement['id']}: {reminder['uid']} {outcome}", file=output)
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
