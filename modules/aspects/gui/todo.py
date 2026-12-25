"""Create one task in the personal Nextcloud CalDAV collection."""

from datetime import UTC, datetime, timedelta
from pathlib import Path
import re
import subprocess
import sys
from uuid import uuid4

from icalendar import Alarm, Calendar, Todo
import pycurl


def parse_due(text):
    value = re.sub(r"^in\s+", "", text.lower())
    value = re.sub(r"(?<!\S)noon(?!\S)", "12:00", value)
    value = re.sub(r"(?<!\S)midnight(?!\S)", "00:00", value)
    result = subprocess.run(["date", "-d", value, "+%s"], capture_output=True)
    if result.returncode:
        sys.exit(f"Error: Invalid due date: {text}")
    epoch = int(result.stdout)
    if re.search(
        r"\d:\d|\dt\d|^@|(?<![a-z])([ap]\.?m\.?|hours?|mins?|minutes?|secs?|seconds?)(?![a-z])",
        value,
    ):
        return datetime.fromtimestamp(epoch, UTC)
    return datetime.fromtimestamp(epoch).date()


def calendar_data(uid, summary, due):
    calendar = Calendar()
    calendar.add("version", "2.0")
    calendar.add("prodid", "-//repparw t//EN")
    task = Todo()
    task.add("uid", uid)
    now = datetime.now(UTC)
    task.add("dtstamp", now)
    task.add("created", now)
    task.add("status", "NEEDS-ACTION")
    task.add("percent-complete", 0)
    task.add("summary", summary)
    if due is not None:
        task.add("due", due)
    if isinstance(due, datetime):
        alarm = Alarm()
        alarm.add("action", "DISPLAY")
        alarm.add("trigger", timedelta(0), parameters={"RELATED": "END"})
        alarm.add("description", summary)
        task.add_component(alarm)
    calendar.add_component(task)
    return calendar.to_ical()


def main(collection, password_file, *args):
    if len(args) not in (1, 2) or not args[0].strip():
        sys.exit('Usage: t "TASK SUMMARY" [DATETIME]')
    summary = args[0].strip().replace("\r\n", "\n").replace("\r", "\n")
    when = args[1].strip() if len(args) == 2 else ""
    due = parse_due(when) if when else None
    try:
        with Path(password_file).open() as f:
            password = f.readline().rstrip("\r\n")
    except OSError:
        sys.exit(f"Error: Nextcloud secret file is unreadable at {password_file}")
    if not password:
        sys.exit(f"Error: Nextcloud secret file is empty at {password_file}")

    uid = str(uuid4())
    with pycurl.Curl() as request:
        request.setopt(pycurl.URL, f"{collection}/{uid}.ics")
        request.setopt(pycurl.USERNAME, "ubritos@gmail.com")
        request.setopt(pycurl.PASSWORD, password)
        request.setopt(pycurl.CONNECTTIMEOUT, 10)
        request.setopt(pycurl.TIMEOUT, 30)
        request.setopt(
            pycurl.HTTPHEADER,
            [
                "If-None-Match: *",
                "Content-Type: text/calendar; charset=utf-8",
            ],
        )
        request.setopt(pycurl.POSTFIELDS, calendar_data(uid, summary, due))
        request.setopt(pycurl.CUSTOMREQUEST, "PUT")
        try:
            response = request.perform_rb()
        except pycurl.error:
            sys.exit("Error: Failed to contact Nextcloud CalDAV")
        status = request.getinfo(pycurl.RESPONSE_CODE)
    if not 200 <= status < 300:
        detail = re.sub(rb"[\x00-\x1f\x7f]", b" ", response[:512]).strip()
        sys.exit(
            f"Error: Failed to create task (HTTP status: {status}).\n{detail.decode(errors='replace')}"
        )
    print(f"Task created: {summary}")


if __name__ == "__main__":
    main(*sys.argv[1:])
