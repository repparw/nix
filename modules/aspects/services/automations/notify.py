#!/usr/bin/env python3
"""Deliver a urlwatch text report to Discord and configured webhooks.

Reads the report from stdin. An empty report (urlwatch calls the shell
reporter with a blank line when only suppressed NEW jobs changed) is a
no-op. Discord goes through the shared ``discord-notify`` binary. Every
URL in ``AUTOMATIONS_WEBHOOK_URLS`` (whitespace or comma separated), plus
``SIDETONE_WEBHOOK_URL`` when set, receives a JSON POST shaped for
Sidetone (https://sidetone.page/docs): ``{"title", "body", "url"}``.
Webhook URLs are credentials; they are never logged. All sinks are tried
even when one fails; the exit code is nonzero if any sink failed.
"""

import hashlib
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request

DISCORD_LIMIT = 2000
WEBHOOK_BODY_LIMIT = 8000
TITLE_LIMIT = 80
SUMMARY_LINE = re.compile(r"^\d+\.\s+(CHANGED|ERROR|NEW):\s+(.+)$", re.MULTILINE)
FIRST_URL = re.compile(r"https?://[^\s)\]]+")


def truncate(text: str, limit: int) -> str:
    return text if len(text) <= limit else text[: limit - 1] + "\u2026"


def report_title(report: str) -> str:
    summaries = [f"{verb} {name}" for verb, name in SUMMARY_LINE.findall(report) if verb != "NEW"]
    title = "urlwatch: " + ("; ".join(summaries) if summaries else "page changes")
    return truncate(title, TITLE_LIMIT)


def webhook_urls() -> list[str]:
    urls: list[str] = []
    raw = os.environ.get("AUTOMATIONS_WEBHOOK_URLS", "")
    urls.extend(url for url in re.split(r"[\s,]+", raw) if url)
    sidetone = os.environ.get("SIDETONE_WEBHOOK_URL", "").strip()
    if sidetone and sidetone not in urls:
        urls.append(sidetone)
    return urls


def notify_discord(report: str, errors: list[str]) -> None:
    binary = os.environ.get("DISCORD_NOTIFY", "discord-notify")
    result = subprocess.run(
        [binary, "post", truncate(report, DISCORD_LIMIT)],
        capture_output=True,
        text=True,
        timeout=60,
        check=False,
    )
    if result.returncode != 0:
        detail = (result.stderr or result.stdout).strip().splitlines()
        errors.append(f"discord-notify failed: {detail[-1] if detail else 'no output'}")


def notify_webhooks(report: str, title: str, errors: list[str]) -> None:
    urls = webhook_urls()
    if not urls:
        return
    payload: dict[str, str] = {"title": title, "body": truncate(report, WEBHOOK_BODY_LIMIT)}
    url_match = FIRST_URL.search(report)
    if url_match:
        payload["url"] = url_match.group(0).rstrip(".,")
    idempotency_key = "urlwatch-" + hashlib.sha256(report.encode()).hexdigest()[:24]
    body = json.dumps(payload).encode()
    for index, url in enumerate(urls):
        request = urllib.request.Request(
            url,
            data=body,
            method="POST",
            headers={
                "Content-Type": "application/json",
                "Idempotency-Key": idempotency_key,
                "User-Agent": "urlwatch-automations-notify/1.0",
            },
        )
        try:
            with urllib.request.urlopen(request, timeout=15) as response:
                response.read()
        except urllib.error.HTTPError as error:
            errors.append(f"webhook {index} returned HTTP {error.code}")
        except urllib.error.URLError as error:
            errors.append(f"webhook {index} unreachable: {error.reason}")


def main() -> int:
    report = sys.stdin.read().strip()
    if not report:
        return 0
    summaries = SUMMARY_LINE.findall(report)
    if summaries and all(verb == "NEW" for verb, _name in summaries):
        return 0
    errors: list[str] = []
    notify_discord(report, errors)
    notify_webhooks(report, report_title(report), errors)
    for error in errors:
        print(f"notify: {error}", file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    raise SystemExit(main())
