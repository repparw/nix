import importlib.util
import json
import os
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "triage", Path(__file__).with_name("triage.py")
)
triage = importlib.util.module_from_spec(spec)
spec.loader.exec_module(triage)


def event(identity="a", **changes):
    result = {
        "schema_version": 1,
        "event_id": identity * 64,
        "host": "alpha",
        "timestamp_us": 1791540000000000,
        "revision": "26.11.20261010.4907291",
        "packages": [
            {"name": "mesa", "from": "26.2.2", "to": "26.2.4"},
            {"name": "firefox", "from": "150.0", "to": "151.0"},
        ],
    }
    result.update(changes)
    return result


class ValidationTests(unittest.TestCase):
    def test_valid_event_passes(self):
        self.assertEqual(triage.decode(json.dumps(event()))["host"], "alpha")

    def test_unknown_fields_rejected(self):
        with self.assertRaises(ValueError):
            triage.decode(json.dumps(event(extra="no")))

    def test_missing_fields_rejected(self):
        broken = event()
        del broken["packages"]
        with self.assertRaises(ValueError):
            triage.decode(json.dumps(broken))

    def test_unknown_host_rejected(self):
        with self.assertRaises(ValueError):
            triage.validate(event(host="workstation"))

    def test_bad_event_id_rejected(self):
        with self.assertRaises(ValueError):
            triage.validate(event(event_id="zz" * 64))

    def test_empty_package_list_rejected(self):
        with self.assertRaises(ValueError):
            triage.validate(event(packages=[]))

    def test_too_many_packages_rejected(self):
        many = [{"name": f"p{i}", "from": "1", "to": "2"} for i in range(33)]
        with self.assertRaises(ValueError):
            triage.validate(event(packages=many))

    def test_package_entry_shape_enforced(self):
        with self.assertRaises(ValueError):
            triage.validate(
                event(packages=[{"name": "mesa", "from": "1", "to": "2", "why": "x"}])
            )
        with self.assertRaises(ValueError):
            triage.validate(event(packages=[{"name": "", "from": "1", "to": "2"}]))
        with self.assertRaises(ValueError):
            triage.validate(
                event(
                    packages=[
                        {"name": "mesa", "from": "1", "to": "2"},
                        {"name": "mesa", "from": "3", "to": "4"},
                    ]
                )
            )

    def test_unpadded_whitespace_rejected(self):
        with self.assertRaises(ValueError):
            triage.validate(event(packages=[{"name": " mesa", "from": "1", "to": "2"}]))

    def test_revision_shape_enforced(self):
        with self.assertRaises(ValueError):
            triage.validate(event(revision="../escape"))
        with self.assertRaises(ValueError):
            triage.validate(event(revision=""))


class IngestTests(unittest.TestCase):
    def setUp(self):
        self.home = Path(tempfile.mkdtemp())
        (self.home / "owner-marker").write_text("x")
        os.chmod(self.home, 0o755)

    def tearDown(self):
        shutil.rmtree(self.home, ignore_errors=True)

    def test_ingest_stores_receipt_and_inbox(self):
        raw = json.dumps(event()).encode()
        ack = triage.ingest(self.home, raw)
        self.assertEqual(ack["event_id"], "a" * 64)
        inbox = self.home / "package-updates" / "inbox" / ("a" * 64 + ".json")
        receipt = self.home / "package-updates" / "receipts" / ("a" * 64 + ".json")
        self.assertTrue(inbox.exists())
        self.assertTrue(receipt.exists())
        self.assertEqual(json.loads(inbox.read_text())["host"], "alpha")

    def test_interrupted_publication_retries_without_a_false_ack(self):
        raw = json.dumps(event()).encode()
        queue = self.home / "package-updates"
        name = "a" * 64 + ".json"
        link = os.link

        def interrupt(src, dst):
            if dst.parent.name == "inbox":
                raise OSError("inbox unavailable")
            link(src, dst)

        with patch("os.link", side_effect=interrupt), self.assertRaises(OSError):
            triage.ingest(self.home, raw)
        self.assertEqual(triage.ingest(self.home, raw), {"event_id": "a" * 64})
        self.assertEqual(json.loads((queue / "inbox" / name).read_bytes()), event())

    def test_interrupted_receipt_keeps_original_inbox_identity(self):
        raw = json.dumps(event()).encode()
        queue = self.home / "package-updates"
        name = "a" * 64 + ".json"
        link = os.link

        def interrupt(src, dst):
            if dst.parent.name == "receipts":
                raise OSError("receipt unavailable")
            link(src, dst)

        with patch("os.link", side_effect=interrupt), self.assertRaises(OSError):
            triage.ingest(self.home, raw)
        self.assertFalse((queue / "receipts" / name).exists())
        with self.assertRaises(ValueError):
            triage.ingest(self.home, json.dumps(event(revision="other")).encode())
        self.assertEqual(triage.ingest(self.home, raw), {"event_id": "a" * 64})
        self.assertEqual(json.loads((queue / "inbox" / name).read_bytes()), event())
        self.assertEqual(json.loads((queue / "receipts" / name).read_bytes()), event())

    def test_reingest_identical_is_idempotent(self):
        raw = json.dumps(event()).encode()
        triage.ingest(self.home, raw)
        triage.ingest(self.home, raw)
        inbox = list((self.home / "package-updates" / "inbox").glob("*.json"))
        self.assertEqual(len(inbox), 1)

    def test_reingest_same_id_different_content_rejected(self):
        triage.ingest(self.home, json.dumps(event()).encode())
        with self.assertRaises(ValueError):
            triage.ingest(self.home, json.dumps(event(revision="other")).encode())

    def test_receipt_prevents_collision_and_requeue_after_inbox_consumed(self):
        triage.ingest(self.home, json.dumps(event()).encode())
        inbox = self.home / "package-updates/inbox" / ("a" * 64 + ".json")
        inbox.unlink()
        self.assertFalse(list((self.home / "package-updates/inbox").glob("*.json")))
        self.assertEqual(
            triage.ingest(self.home, json.dumps(event()).encode()),
            {"event_id": "a" * 64},
        )
        self.assertFalse(list((self.home / "package-updates/inbox").glob("*.json")))
        with self.assertRaises(ValueError):
            triage.ingest(self.home, json.dumps(event(revision="different")).encode())

    def test_decode_rejects_duplicate_fields_and_oversize(self):
        with self.assertRaises(ValueError):
            triage.decode(b" " * (triage.MAX_BYTES + 1))
        with self.assertRaises(ValueError):
            triage.decode(b'{"host":"alpha","host":"pi"}')


if __name__ == "__main__":
    unittest.main()
