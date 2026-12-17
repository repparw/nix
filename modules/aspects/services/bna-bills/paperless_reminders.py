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
    timestamp = engine.datetime.datetime.now(engine.datetime.timezone.utc).strftime(
        "%Y%m%dT%H%M%SZ"
    )
    title = engine.escape_ics_text(summary)
    lines = [
        "BEGIN:VCALENDAR",
        "VERSION:2.0",
        "PRODID:-//epsilon//Bill Reminders//EN",
        "BEGIN:VTODO",
        f"UID:{uid}",
        f"DTSTAMP:{timestamp}",
        f"CREATED:{timestamp}",
        f"LAST-MODIFIED:{timestamp}",
        f"SUMMARY:{title}",
        f"DUE;VALUE=DATE:{due.replace('-', '')}",
        "STATUS:NEEDS-ACTION",
        "PRIORITY:5",
        "CATEGORIES:Bills",
    ]
    if description:
        lines.append(f"DESCRIPTION:{engine.escape_ics_text(description)}")
    for offset in ("PT0S",) if description else ("-P1D", "PT0S"):
        lines.extend(
            [
                "BEGIN:VALARM",
                "ACTION:DISPLAY",
                f"TRIGGER;RELATED=END:{offset}",
                f"DESCRIPTION:{title}",
                "END:VALARM",
            ]
        )
    lines.extend(["END:VTODO", "END:VCALENDAR", ""])
    return {"uid": uid, "ics": "\r\n".join(map(engine.fold_ics_line, lines))}


def review_task(engine, statement, reason):
    source = re.fullmatch(r"mail-([0-9a-f]+)", statement["id"])
    if source is None:
        raise ValueError("Review requires a stable Gmail message ID")
    message_id = source[1]
    received = dt.date.fromisoformat(statement["received_date"]).isoformat()
    return task(
        engine,
        f"bill-review-{message_id}@epsilon",
        "Review bank statement",
        received,
        f"{REVIEW_REASONS[reason]}\nhttps://mail.google.com/mail/u/0/#all/{message_id}",
    )


def decide(engine, statement):
    if reason := statement.get("reason"):
        return review_task(engine, statement, reason), True
    try:
        return reminder_from_statement(
            engine, statement["slug"], statement["text"]
        ), False
    except ValueError:
        if "received_date" not in statement:
            raise
        return review_task(engine, statement, "unrecognized-layout"), True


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


def init_ledger(ledger):
    ledger.execute("CREATE TABLE IF NOT EXISTS delivered (uid TEXT PRIMARY KEY)")
    ledger.execute(
        "CREATE TABLE IF NOT EXISTS watermark ("
        "uid_validity INTEGER PRIMARY KEY, "
        "last_uid INTEGER NOT NULL"
        ")"
    )
    ledger.execute(
        "CREATE TABLE IF NOT EXISTS archived ("
        "uid_validity INTEGER NOT NULL, "
        "mail_uid INTEGER NOT NULL, "
        "document_id INTEGER NOT NULL, "
        "PRIMARY KEY (uid_validity, mail_uid, document_id)"
        ")"
    )


def read_watermark(ledger_path, after_uid, uid_validity):
    from pathlib import Path

    if not Path(ledger_path).exists():
        return after_uid
    ledger = sqlite3.connect(ledger_path)
    try:
        init_ledger(ledger)
        row = ledger.execute(
            "SELECT last_uid FROM watermark WHERE uid_validity = ?",
            (int(uid_validity),),
        ).fetchone()
    finally:
        ledger.close()
    return max(after_uid, row[0]) if row else after_uid


def is_archived(ledger, uid_validity, mail_uid, document_id):
    if uid_validity is None:
        return False
    return (
        ledger.execute(
            "SELECT 1 FROM archived "
            "WHERE uid_validity = ? AND mail_uid = ? AND document_id = ?",
            (int(uid_validity), int(mail_uid), int(document_id)),
        ).fetchone()
        is not None
    )


def commit_state(ledger_path, uid_validity, last_uid, archived_items=()):
    ledger = sqlite3.connect(ledger_path)
    try:
        init_ledger(ledger)
        with ledger:
            for item in archived_items:
                ledger.execute(
                    "INSERT OR IGNORE INTO archived (uid_validity, mail_uid, document_id) "
                    "VALUES (?, ?, ?)",
                    (
                        int(uid_validity),
                        int(item["mail_uid"]),
                        int(item["document_id"]),
                    ),
                )
            ledger.execute(
                "INSERT INTO watermark (uid_validity, last_uid) VALUES (?, ?) "
                "ON CONFLICT(uid_validity) DO UPDATE SET "
                "last_uid = MAX(watermark.last_uid, excluded.last_uid)",
                (int(uid_validity), int(last_uid)),
            )
    finally:
        ledger.close()


def main():
    import argparse
    import importlib.util
    import json
    import sys

    cli = argparse.ArgumentParser()
    cli.add_argument("engine", help="Path to epsilon's Banco Nación statement parser")
    cli.add_argument("--write", action="store_true")
    cli.add_argument("--ledger", help="SQLite ledger of delivered reminder IDs")
    cli.add_argument("--archive-ready", action="store_true")
    cli.add_argument(
        "--uid-validity",
        type=int,
        help="IMAP UIDVALIDITY scoping archive deduplication",
    )
    cli.add_argument(
        "--read-watermark",
        nargs=2,
        type=int,
        metavar=("AFTER_UID", "UID_VALIDITY"),
        help="Print effective starting UID from persisted watermark",
    )
    cli.add_argument(
        "--commit-watermark",
        nargs=2,
        type=int,
        metavar=("UID_VALIDITY", "LAST_UID"),
        help="Persist contiguous settled watermark (and optional archived items)",
    )
    cli.add_argument(
        "--commit-archived",
        action="store_true",
        help="Read archived items JSON from stdin and commit with --commit-watermark",
    )
    arguments = cli.parse_args()
    if arguments.commit_archived and not arguments.commit_watermark:
        cli.error("--commit-archived requires --commit-watermark")
    if arguments.read_watermark and arguments.commit_watermark:
        cli.error("--read-watermark and --commit-watermark are mutually exclusive")
    if arguments.read_watermark is not None:
        if not arguments.ledger:
            cli.error("--read-watermark requires --ledger")
        after_uid, uid_validity = arguments.read_watermark
        print(read_watermark(arguments.ledger, after_uid, uid_validity))
        return
    if arguments.commit_watermark is not None:
        if not arguments.ledger:
            cli.error("--commit-watermark requires --ledger")
        uid_validity, last_uid = arguments.commit_watermark
        if arguments.commit_archived:
            archive_result = json.load(sys.stdin)
            if isinstance(archive_result, dict):
                archived_items = archive_result.get("archived", ())
                pending_uids = archive_result.get("pending_uids", ())
                if pending_uids:
                    last_uid = min(last_uid, min(int(uid) for uid in pending_uids) - 1)
            else:
                archived_items = archive_result
        else:
            archived_items = ()
        commit_state(arguments.ledger, uid_validity, last_uid, archived_items)
        return
    if arguments.write and not arguments.ledger:
        cli.error("--write requires --ledger")
    payload = json.load(sys.stdin)
    statements = payload["events"] if isinstance(payload, dict) else payload
    ledger = sqlite3.connect(arguments.ledger) if arguments.write else None
    try:
        if ledger is not None:
            init_ledger(ledger)
        spec = importlib.util.spec_from_file_location("bna_bills", arguments.engine)
        engine = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(engine)
        failures = 0
        ready = []
        for statement in statements:
            review = bool(statement.get("reason"))
            try:
                reminder, review = decide(engine, statement)
                if arguments.write:
                    outcome = deliver(ledger, reminder, review)
                    if (
                        not review
                        and "mail_uid" in statement
                        and not is_archived(
                            ledger,
                            arguments.uid_validity,
                            statement["mail_uid"],
                            statement["document_id"],
                        )
                    ):
                        ready.append(
                            {key: statement[key] for key in ("mail_uid", "document_id")}
                        )
                else:
                    outcome = "validated"
                if outcome:
                    output = sys.stderr if arguments.archive_ready else sys.stdout
                    print(
                        f"{statement['id']}: {reminder['uid']} {outcome}", file=output
                    )
            except (ValueError, OSError) as error:
                failures += 1
                kind = "Manual review delivery" if review else "Reminder delivery"
                print(f"{kind} failed for {statement['id']}: {error}", file=sys.stderr)
        if arguments.archive_ready:
            print(json.dumps(ready))
        if failures:
            raise SystemExit(1)
    finally:
        if ledger is not None:
            ledger.close()


if __name__ == "__main__":
    main()
