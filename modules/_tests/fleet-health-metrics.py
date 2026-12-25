import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("collector", sys.argv.pop(1))
collector = importlib.util.module_from_spec(spec)
spec.loader.exec_module(collector)


class MetricsTests(unittest.TestCase):
    def test_required_units_use_one_ordered_query(self):
        states = [
            "failed",
            "active",
            "inactive",
            "reloading",
            "activating",
            "deactivating",
            "refreshing",
            "maintenance",
        ]
        units = [f"container@{i}.service" for i in range(len(states))]
        with patch.object(subprocess, "run") as run:
            self.assertEqual(collector.required_unit_metrics([]), [])
            run.return_value = SimpleNamespace(returncode=0, stdout="\n".join(states))
            lines = collector.required_unit_metrics(units)
        run.assert_called_once()
        self.assertEqual(
            run.call_args.args[0], ["systemctl", "is-active", "--", *units]
        )
        self.assertEqual(run.call_args.kwargs["timeout"], 10)
        self.assertEqual(
            lines,
            [
                f'fleet_required_unit_active{{name="{unit}"}} {value}\n'
                for unit, value in zip(units, [0, 1, 0, 1, 0, 0, 1, 0], strict=True)
            ],
        )

    def test_inactive_and_missing_units_are_reported(self):
        for code in (3, 4):
            with self.subTest(code=code), patch.object(subprocess, "run") as run:
                run.return_value = SimpleNamespace(returncode=code, stdout="inactive\n")
                self.assertEqual(
                    collector.required_unit_metrics(["example.service"]),
                    ['fleet_required_unit_active{name="example.service"} 0\n'],
                )

    def test_invalid_unit_query_aborts_publication(self):
        settings = {
            "requiredUnits": ["a.service", "b.service"],
            "probes": [],
            "exports": [],
        }
        with (
            patch.object(sys, "argv", ["collector", "settings.json"]),
            patch.object(Path, "read_text", return_value=json.dumps(settings)),
            patch.object(Path, "exists", return_value=False),
            patch.object(collector, "command", return_value=""),
            patch.object(collector, "reboot_required", return_value=0),
            patch.object(collector, "atomic_write") as write,
            patch.object(subprocess, "run") as run,
        ):
            for code, output in [
                (1, "active\ninactive\n"),
                (0, "active\n"),
                (0, "active\nunknown\n"),
                (3, "active\ninactive\n"),
            ]:
                run.return_value = SimpleNamespace(returncode=code, stdout=output)
                with (
                    self.subTest(code=code, output=output),
                    self.assertRaises(RuntimeError),
                ):
                    collector.main()
            run.side_effect = subprocess.TimeoutExpired("systemctl", 10)
            with self.assertRaises(subprocess.TimeoutExpired):
                collector.main()
            write.assert_not_called()

    def test_unchanged_state_still_publishes_fresh_metrics(self):
        settings = {"requiredUnits": [], "probes": [], "exports": []}
        with (
            patch.object(sys, "argv", ["collector", "settings.json"]),
            patch.object(
                Path, "read_text", side_effect=[json.dumps(settings), '{"since": 1}']
            ),
            patch.object(Path, "exists", side_effect=[True, False]),
            patch.object(collector, "command", return_value=""),
            patch.object(collector, "reboot_required", return_value=0),
            patch.object(collector.time, "time", return_value=20),
            patch.object(collector, "atomic_write") as write,
        ):
            collector.main()
        write.assert_called_once()
        path, text = write.call_args.args
        self.assertEqual(path.name, "fleet-host.prom")
        self.assertIn("fleet_backup_monitoring_since_timestamp_seconds 1\n", text)
        self.assertIn(
            'fleet_health_collection_timestamp_seconds{collector="host"} 20\n', text
        )

    def test_sleeping_mount_is_never_accessed(self):
        disk = {"mount": "/media", "warn": 95, "crit": 98, "sleeping": True}
        mounts = collector.mounted_filesystems(
            "1 0 0:1 / /media rw - autofs systemd-1 rw"
        )

        def forbidden(_path):
            self.fail("an unmounted media path was accessed")

        text, cached = collector.disk_metrics(
            [disk], {}, mounts, forbidden, forbidden, now=10
        )
        self.assertIn('fleet_disk_mounted{mountpoint="/media",sleeping="true"} 0', text)
        self.assertNotIn("fleet_disk_used_percent", text)
        self.assertEqual(cached, {})

    def test_cached_media_usage_survives_unmount(self):
        disk = {"mount": "/media", "warn": 95, "crit": 98, "sleeping": True}
        text, _ = collector.disk_metrics(
            [disk], {"/media": {"percent": 96, "observed": 10}}, {}, now=20
        )
        self.assertIn(
            'fleet_disk_used_percent{mountpoint="/media",sleeping="true"} 96', text
        )
        self.assertIn(
            'fleet_disk_observed_timestamp_seconds{mountpoint="/media",sleeping="true"} 10',
            text,
        )

    def test_reserved_blocks_match_df_and_thresholds_survive(self):
        stats = SimpleNamespace(f_blocks=1000, f_bfree=300, f_bavail=200)
        text, _ = collector.disk_metrics(
            [{"mount": "/persist", "warn": 70, "crit": 85}],
            {},
            {"/persist": "ext4"},
            lambda _: stats,
            now=10,
        )
        self.assertIn(
            'fleet_disk_used_percent{mountpoint="/persist",sleeping="false"} 78', text
        )
        self.assertIn(
            'fleet_disk_critical_percent{mountpoint="/persist",sleeping="false"} 85',
            text,
        )

    def test_btrfs_allocation_is_bytes_not_device_slack(self):
        data = (
            "Device unallocated: 1073741824\nMetadata,DUP: Size:1000, Used:860 (86.00%)"
        )
        self.assertEqual(
            collector.btrfs_usage(data),
            {"metadata_percent": 86, "unallocated_bytes": 1073741824},
        )
        with self.assertRaises(ValueError):
            collector.btrfs_usage("metadata unavailable")

    def test_atomic_publish_replaces_complete_file(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "facts.prom"
            collector.atomic_write(path, "previous 1\n")
            collector.atomic_write(
                path, collector.metric("unit_active", 0, name='unit"\\name')
            )
            self.assertEqual(list(Path(root).iterdir()), [path])
            self.assertEqual(path.stat().st_mode & 0o777, 0o644)
            self.assertIn('name="unit\\"\\\\name"', path.read_text())

    def test_reboot_metric_follows_predicate_exit_codes(self):
        def outcome(code, stderr=b""):
            return lambda *_args, **_kwargs: SimpleNamespace(
                returncode=code, stderr=stderr, stdout=b""
            )

        self.assertEqual(collector.reboot_required(run=outcome(0)), 1)
        self.assertEqual(collector.reboot_required(run=outcome(1)), 0)
        with self.assertRaises(ValueError):
            collector.reboot_required(
                run=outcome(2, b"missing /run/booted-system/kernel")
            )
        with self.assertRaises(ValueError):
            collector.reboot_required(run=outcome(255, b""))

    def test_backup_success_is_not_inferred_from_export_preparation(self):
        settings = {
            "requiredUnits": [],
            "exports": ["paperless"],
            "claroReplica": True,
            "probes": ["paperless"],
        }
        report = {"finishedAt": 99, "exports": {"paperless": {"status": "complete"}}}

        def exists(path):
            return str(path).endswith("offsite.json")

        with (
            patch.object(collector, "command", return_value="failed.service"),
            patch.object(collector, "reboot_required", return_value=0),
            patch.object(Path, "exists", exists),
            patch.object(Path, "is_file", side_effect=[True, False]),
            patch.object(
                Path,
                "read_text",
                lambda path: "42" if path.name == "pi" else json.dumps(report),
            ),
        ):
            text, state = collector.host_metrics(settings, {}, 100)
            rebooted, _ = collector.host_metrics(settings, state, 200)
        self.assertIn('fleet_failed_unit{name="failed.service"} 1', text)
        self.assertIn(
            'fleet_backup_claro_monitoring_since_timestamp_seconds{host="pi"} 100', text
        )
        for sample in (text, rebooted):
            self.assertIn(
                'fleet_backup_claro_last_success_timestamp_seconds{host="pi"} 42',
                sample,
            )
        self.assertIn("fleet_backup_last_success_timestamp_seconds 0", text)
        self.assertIn('fleet_backup_export_complete{export="paperless"} 1', text)
        self.assertEqual(state["since"], 100)

    def test_facts_are_published_when_the_state_write_fails(self):
        writes = []

        def fake_write(path, text):
            writes.append(str(path))
            if str(path).endswith("host.json"):
                raise OSError(28, "No space left on device")

        with (
            patch.object(sys, "argv", ["collector", "settings.json"]),
            patch.object(collector, "atomic_write", side_effect=fake_write),
            patch.object(
                collector,
                "host_metrics",
                return_value=("fleet_failed_units 0\n", {"since": 1}),
            ),
            patch.object(Path, "exists", return_value=False),
            patch.object(Path, "read_text", return_value="{}"),
            patch.object(sys, "stderr", io.StringIO()) as stderr,
            patch.dict(os.environ, {"STATE_DIRECTORY": "/state"}),
        ):
            collector.main()

        self.assertEqual(
            writes,
            ["/var/lib/fleet-metrics/textfile/fleet-host.prom", "/state/host.json"],
        )
        self.assertIn("could not update /state/host.json", stderr.getvalue())

    def test_failed_unit_metric_is_per_unit_and_absent_when_healthy(self):
        settings = {"requiredUnits": [], "exports": [], "probes": []}
        with (
            patch.object(
                collector, "command", return_value="first.service\nsecond.service"
            ),
            patch.object(collector, "reboot_required", return_value=0),
            patch.object(Path, "exists", return_value=False),
        ):
            text, _ = collector.host_metrics(settings, {}, 100)
        self.assertIn('fleet_failed_unit{name="first.service"} 1', text)
        self.assertIn('fleet_failed_unit{name="second.service"} 1', text)
        self.assertIn("fleet_failed_units 2", text)

        with (
            patch.object(collector, "command", return_value=""),
            patch.object(collector, "reboot_required", return_value=0),
            patch.object(Path, "exists", return_value=False),
        ):
            healthy, _ = collector.host_metrics(settings, {}, 101)
        self.assertNotIn("fleet_failed_unit{", healthy)
        self.assertIn("fleet_failed_units 0", healthy)


unittest.main()
