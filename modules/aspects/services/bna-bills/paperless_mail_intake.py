"""Read new bank mail without marking it seen, and archive confirmed deliveries."""

import datetime as dt
import hashlib
import json
import re
import sys
from email import policy
from email.parser import BytesParser
from email.utils import parseaddr
from html.parser import HTMLParser
from zoneinfo import ZoneInfo

SENDERS = {
    "info@eresumen.com": "bapro",
    "mcna@mailing.bna.com.ar": "bna-mastercard",
    "navi@mailing.bna.com.ar": "bna-visa",
}
GMAIL_QUERY = (
    '"from:(info@eresumen.com OR mcna@mailing.bna.com.ar OR navi@mailing.bna.com.ar)"'
)
ALL_MAIL = '"[Gmail]/All Mail"'
IMPORT_GRACE = dt.timedelta(minutes=40)


class HTMLText(HTMLParser):
    def __init__(self):
        super().__init__()
        self.parts = []

    def handle_data(self, data):
        self.parts.append(data)


def bank_mail(raw):
    message = BytesParser(policy=policy.default).parsebytes(raw)
    sender = parseaddr(str(message.get("From", "")))[1].lower()
    slug = SENDERS.get(sender)
    if slug is None:
        return None
    if slug == "bapro":
        subject = str(message.get("Subject", "")).lower()
        if "resumen" not in subject:
            return None
        slug += "-mastercard" if "mastercard" in subject else "-visa"

    part = message.get_body(preferencelist=("plain", "html"))
    body = part.get_content() if part else ""
    if part and part.get_content_type() == "text/html":
        parser = HTMLText()
        parser.feed(body)
        body = " ".join(parser.parts)

    checksums = []
    for attachment in message.walk():
        name = attachment.get_filename() or ""
        if attachment.get_content_type() == "application/pdf" or name.lower().endswith(
            ".pdf"
        ):
            content = attachment.get_payload(decode=True)
            if content:
                # Paperless 3.5 uses SHA-256 to identify stored document byte content.
                checksums.append(hashlib.sha256(content).hexdigest())
    return slug, body, checksums


def import_failure(checksums, received, now, root):
    if now - received < IMPORT_GRACE:
        return None
    if not checksums:
        return "missing-pdf"
    if root:
        return "unreadable-import"
    return "import-not-completed"


def _check(status_result, operation):
    status, result = status_result
    if status != "OK":
        raise RuntimeError(f"Gmail {operation} failed")
    return result


def open_inbox(client, validity, *, readonly):
    if "X-GM-EXT-1" not in client.capabilities:
        raise RuntimeError("Gmail label extension unavailable")
    _check(client.select(ALL_MAIL, readonly=readonly), "select")
    identity = client.response("UIDVALIDITY")[1][0]
    if identity != str(validity).encode():
        raise RuntimeError(
            "Gmail UIDVALIDITY changed; bank-mail watermark needs review"
        )


def collect_batch(client, after_uid, now, match_statement):
    first = str(after_uid + 1)
    ids = _check(
        client.uid("SEARCH", None, "UID", first + ":*", "X-GM-RAW", GMAIL_QUERY),
        "search",
    )
    events = []
    scanned_uids = []
    pending_uids = []
    for uid in sorted(ids[0].split(), key=int):
        uid_int = int(uid)
        if uid_int <= after_uid:
            continue
        scanned_uids.append(uid_int)
        response = _check(
            client.uid("FETCH", uid, "(X-GM-MSGID INTERNALDATE BODY.PEEK[])"), "fetch"
        )
        metadata, raw = next(part for part in response if isinstance(part, tuple))
        receipt = re.search(rb'INTERNALDATE "([^"]+)"', metadata)
        identity = re.search(rb"X-GM-MSGID (\d+)", metadata)
        if receipt is None or identity is None:
            raise RuntimeError(
                "Gmail response omitted statement identity or received date"
            )
        received = dt.datetime.strptime(
            receipt[1].decode().strip(), "%d-%b-%Y %H:%M:%S %z"
        )
        parsed = bank_mail(raw)
        if parsed is None:
            continue
        slug, body, checksums = parsed
        root, text = match_statement(slug, checksums)
        event = {
            "id": f"mail-{int(identity[1]):x}",
            "mail_uid": uid_int,
            "slug": slug,
            "received_date": received.astimezone(
                ZoneInfo("America/Argentina/Buenos_Aires")
            )
            .date()
            .isoformat(),
        }
        if text:
            events.append(
                {
                    **event,
                    "document_id": root,
                    "text": body if slug.startswith("bapro-") else text,
                }
            )
        elif reason := import_failure(checksums, received, now, root):
            events.append({**event, "reason": reason})
        else:
            pending_uids.append(uid_int)
    if pending_uids:
        last_uid = max(after_uid, min(pending_uids) - 1)
    elif scanned_uids:
        last_uid = max(after_uid, max(scanned_uids))
    else:
        last_uid = after_uid
    return {
        "events": events,
        "last_uid": last_uid,
        "pending_uids": pending_uids,
    }


def collect(client, after_uid, now, match_statement):
    yield from collect_batch(client, after_uid, now, match_statement)["events"]


def archive(client, ready, after_uid, clear_document_inbox):
    archived = []
    pending_uids = []
    for item in ready:
        uid = int(item["mail_uid"])
        if uid <= after_uid:
            raise ValueError("Archive acknowledgement precedes bank-mail watermark")
        candidates = _check(
            client.uid(
                "SEARCH",
                None,
                "UID",
                str(uid),
                "X-GM-RAW",
                '"in:inbox label:paperless-imported"',
            ),
            "archive search",
        )
        if str(uid).encode() in candidates[0].split():
            _check(
                client.uid("STORE", str(uid), "-X-GM-LABELS", r"(\Inbox)"), "archive"
            )
            clear_document_inbox(item["document_id"])
            archived.append(item)
            continue
        in_inbox = _check(
            client.uid(
                "SEARCH",
                None,
                "UID",
                str(uid),
                "X-GM-RAW",
                '"in:inbox"',
            ),
            "archive inbox check",
        )
        if str(uid).encode() in in_inbox[0].split():
            pending_uids.append(uid)
            continue
        clear_document_inbox(item["document_id"])
        archived.append(item)
    return {
        "archived": archived,
        "pending_uids": pending_uids,
    }


def main():
    from documents.models import Document
    from paperless_mail.mail import get_mailbox, mailbox_login
    from paperless_mail.models import MailAccount

    from paperless_statements import match_statement

    operation, after_uid, validity = sys.argv[1:]
    acknowledgements = json.load(sys.stdin) if operation == "archive" else []
    if operation == "archive" and not acknowledgements:
        print(json.dumps({"archived": [], "pending_uids": []}))
        return
    account = MailAccount.objects.get(name="Gmail Paperless")
    with get_mailbox(
        account.imap_server, account.imap_port, account.imap_security
    ) as mailbox:
        mailbox_login(mailbox, account)
        client = mailbox.client
        open_inbox(client, int(validity), readonly=operation == "collect")
        if operation == "collect":
            print(
                json.dumps(
                    collect_batch(
                        client,
                        int(after_uid),
                        dt.datetime.now(dt.timezone.utc),
                        match_statement,
                    )
                )
            )
        elif operation == "archive":

            def clear_inbox(root_id):
                documents = Document.objects.filter(
                    pk=root_id
                ) | Document.objects.filter(root_document_id=root_id)
                for document in documents:
                    tags = list(document.tags.filter(is_inbox_tag=True))
                    if tags:
                        document.tags.remove(*tags)

            print(
                json.dumps(
                    archive(client, acknowledgements, int(after_uid), clear_inbox)
                )
            )
        else:
            raise ValueError("Unknown bank-mail intake operation")


if __name__ == "__main__":
    main()
