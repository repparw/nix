"""Select bank attachments that Paperless consumed and categorized successfully."""

import json
import subprocess
import sys

from documents.models import Document, PaperlessTask

BANK_SLUGS = {"Banco Nación": "bna", "Banco Provincia": "bapro"}


def categorized_roots():
    return Document.objects.filter(
        root_document_id__isnull=True,
        deleted_at__isnull=True,
        document_type__name="Credit card statement",
        correspondent__name__in=BANK_SLUGS,
    ).select_related("correspondent")


def card_slug(root):
    brands = list(
        root.custom_fields.filter(
            field__name="Card brand",
            deleted_at__isnull=True,
        ).values_list("value_text", flat=True)
    )
    if len(brands) != 1 or brands[0] not in {"Visa", "Mastercard"}:
        return None
    return f"{BANK_SLUGS[root.correspondent.name]}-{brands[0].lower()}"


def readable_statement(root, slug):
    latest = (
        Document.objects.filter(root_document=root, deleted_at__isnull=True)
        .order_by(
            "-version_index",
            "-id",
        )
        .first()
        or root
    )
    if not latest.content or not latest.content.strip() or not latest.filename:
        return None
    ids = {root.pk, latest.pk}
    successful = PaperlessTask.objects.filter(
        task_type=PaperlessTask.TaskType.CONSUME_FILE,
        status=PaperlessTask.Status.SUCCESS,
        result_data__document_id__in=ids,
    ).values_list("result_data__document_id", flat=True)
    if set(successful) != ids:
        return None
    if slug.startswith("bna-"):
        try:
            return subprocess.run(
                ["pdftotext", str(latest.source_path), "-"],
                check=True,
                capture_output=True,
                text=True,
                timeout=60,
            ).stdout
        except (OSError, subprocess.SubprocessError):
            return None
    return latest.content


def match_statement(slug, checksums):
    matched = None
    for root in categorized_roots().filter(checksum__in=checksums).order_by("-pk"):
        if card_slug(root) != slug:
            continue
        matched = root.pk
        if text := readable_statement(root, slug):
            return root.pk, text
    return matched, None


def audit_statements(root_ids):
    for root in categorized_roots().filter(pk__in=root_ids):
        slug = card_slug(root)
        if not slug or slug == "bapro-mastercard":
            continue
        if text := readable_statement(root, slug):
            yield {"id": root.pk, "slug": slug, "text": text}


if __name__ == "__main__":
    if len(sys.argv) < 3 or sys.argv[1] != "audit":
        raise SystemExit("Supply explicit audit document IDs")
    print(json.dumps(list(audit_statements([int(value) for value in sys.argv[2:]]))))
