"""Emit categorized statement text from the latest successfully stored versions."""
import json
import subprocess
import sys

from documents.models import Document, PaperlessTask


def ready_statements(after_id, root_ids=None):
    roots = Document.objects.filter(
        id__gt=after_id, root_document_id__isnull=True, deleted_at__isnull=True,
        document_type__name="Credit card statement",
        correspondent__name__in=("Banco Nación", "Banco Provincia"),
    ).select_related("correspondent").prefetch_related("tags")
    if root_ids is not None:
        roots = roots.filter(id__in=root_ids)
    consumed = PaperlessTask.objects.filter(
        task_type=PaperlessTask.TaskType.CONSUME_FILE,
        status=PaperlessTask.Status.SUCCESS,
    )
    result = []
    for root in roots:
        tags = {tag.name for tag in root.tags.all()}
        brands = list(root.custom_fields.filter(
            field__name="Card brand", deleted_at__isnull=True,
        ).values_list("value_text", flat=True))
        if len(brands) != 1 or brands[0] not in {"Visa", "Mastercard"}:
            continue
        brand = brands[0].lower()
        bank = "bna" if root.correspondent.name == "Banco Nación" else "bapro"
        slug = f"{bank}-{brand}"
        if slug == "bapro-mastercard":
            continue
        if root_ids is None and "Email" not in tags:
            continue
        latest = Document.objects.filter(root_document=root, deleted_at__isnull=True).order_by(
            "-version_index", "-id",
        ).first() or root
        if not latest.content or not latest.content.strip() or not latest.filename:
            continue
        document_ids = {root.pk, latest.pk}
        successful_ids = set(consumed.filter(result_data__document_id__in=document_ids).values_list(
            "result_data__document_id", flat=True,
        ))
        if successful_ids != document_ids:
            continue
        text = latest.content
        if bank == "bna":
            try:
                text = subprocess.run(
                    ["pdftotext", str(latest.source_path), "-"], check=True,
                    capture_output=True, text=True, timeout=60,
                ).stdout
            except (OSError, subprocess.SubprocessError):
                result.append({"id": root.pk, "slug": slug, "error": "PDF text extraction failed"})
                continue
        result.append({"id": root.pk, "slug": slug, "text": text})
    return result


args = sys.argv[1:]
if not args:
    raise SystemExit("Supply a production ID watermark or explicit audit document IDs")
if args[0] == "audit":
    records = ready_statements(0, [int(value) for value in args[1:]])
else:
    records = ready_statements(int(args[0]))
print(json.dumps(records))
