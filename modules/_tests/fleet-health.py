import importlib.util
import io
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

SCRIPT_PATH = Path(sys.argv.pop(1))
spec = importlib.util.spec_from_file_location("fleet_health", SCRIPT_PATH)
fleet_health = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fleet_health)

NOW = 1_700_000_060

HEALTHY_PROM = """\
fleet_failed_units 0
fleet_reboot_required 0
fleet_required_unit_active{name="container@caddy.service"} 1
fleet_required_unit_active{name="traefik.service"} 1
fleet_backup_last_success_timestamp_seconds 1699992860
fleet_backup_monitoring_since_timestamp_seconds 1699900000
fleet_health_collection_timestamp_seconds{collector="host"} 1700000000
"""

FAILED_BACKUP_PROM = """\
fleet_failed_units 1
fleet_reboot_required 0
fleet_failed_unit{name="restic-backups-offsite.service"} 1
fleet_required_unit_active{name="traefik.service"} 1
fleet_backup_last_success_timestamp_seconds 1699900000
fleet_backup_monitoring_since_timestamp_seconds 1699800000
fleet_backup_export_complete{export="paperless"} 0
fleet_backup_export_report_timestamp_seconds 1699999000
fleet_health_collection_timestamp_seconds{collector="host"} 1700000010
"""

STALE_PROM = """\
fleet_failed_units 0
fleet_reboot_required 0
fleet_required_unit_active{name="traefik.service"} 1
fleet_backup_last_success_timestamp_seconds 1699992860
fleet_backup_monitoring_since_timestamp_seconds 1699900000
fleet_health_collection_timestamp_seconds{collector="host"} 1699999000
"""

NEVER_BACKED_UP_PROM = """\
fleet_failed_units 0
fleet_reboot_required 1
fleet_required_unit_active{name="traefik.service"} 1
fleet_backup_last_success_timestamp_seconds 0
fleet_backup_monitoring_since_timestamp_seconds 1699900000
fleet_health_collection_timestamp_seconds{collector="host"} 1700000020
"""


def parse_text_rows(text):
    rows = {}
    for line in text.strip().splitlines():
        cols = line.split("\t")
        host, status = cols[0], cols[1]
        fields = {}
        for col in cols[2:]:
            key, value = col.split("=", 1)
            fields[key] = value
        rows[host] = {"status": status, **fields}
    return rows


class FleetHealthTests(unittest.TestCase):
    def assert_text_matches_json(self, report, text):
        rows = parse_text_rows(text)
        self.assertEqual(list(rows.keys()), [h["host"] for h in report["hosts"]])
        for entry in report["hosts"]:
            row = rows[entry["host"]]
            self.assertEqual(row["status"], entry["status"])
            if entry["collected_at"] is None:
                self.assertEqual(row["failed"], "unknown")
                self.assertEqual(row["required"], "unknown")
                self.assertEqual(row["reboot"], "unknown")
                self.assertEqual(row["backup"], "unknown")
                self.assertEqual(row["detail"], "; ".join(entry["issues"]))
            else:
                expected_reboot = "yes" if entry["reboot_required"] else "no"
                self.assertEqual(row["reboot"], expected_reboot)
                if entry["failed_units"]:
                    self.assertTrue(
                        row["failed"].startswith(f"{len(entry['failed_units'])}(")
                    )
                    for unit in entry["failed_units"]:
                        self.assertIn(unit, row["failed"])
                else:
                    self.assertEqual(row["failed"], "0")
                active = len(entry["required_services"]["active"])
                total = active + len(entry["required_services"]["inactive"])
                self.assertTrue(row["required"].startswith(f"{active}/{total}"))
                b_status = entry["backup"]["status"]
                if b_status == "healthy":
                    self.assertTrue(row["backup"].startswith("ok("))
                else:
                    self.assertTrue(row["backup"].startswith(f"{b_status}("))
                if entry["stale"]:
                    self.assertTrue(row["age"].endswith("(stale)"))

    def test_healthy_host_text_and_json_agree(self):
        with tempfile.TemporaryDirectory() as root:
            prom = Path(root) / "fleet-host.prom"
            prom.write_text(HEALTHY_PROM)
            report = fleet_health.collect_report(
                {"alpha": "100.80.210.20"},
                local_host="alpha",
                local_only=True,
                metrics_path=str(prom),
                now=NOW,
            )
            text = fleet_health.format_text(report)

        self.assertEqual(report["status"], "healthy")
        host = report["hosts"][0]
        self.assertEqual(host["status"], "healthy")
        self.assertEqual(host["failed_units"], [])
        self.assertEqual(
            host["required_services"],
            {"active": ["container@caddy.service", "traefik.service"], "inactive": []},
        )
        self.assertFalse(host["reboot_required"])
        self.assertEqual(host["backup"]["status"], "healthy")
        self.assertFalse(host["stale"])
        self.assert_text_matches_json(report, text)

    def test_failed_backup_text_and_json_agree(self):
        with tempfile.TemporaryDirectory() as root:
            prom = Path(root) / "fleet-host.prom"
            prom.write_text(FAILED_BACKUP_PROM)
            report = fleet_health.collect_report(
                {"pi": "100.75.79.3"},
                local_host="pi",
                local_only=True,
                metrics_path=str(prom),
                now=NOW,
            )
            text = fleet_health.format_text(report)

        self.assertEqual(report["status"], "unhealthy")
        host = report["hosts"][0]
        self.assertEqual(host["status"], "unhealthy")
        self.assertEqual(host["failed_units"], ["restic-backups-offsite.service"])
        self.assertEqual(host["backup"]["status"], "failed")
        self.assertEqual(host["backup"]["incomplete_exports"], ["paperless"])
        self.assert_text_matches_json(report, text)

    def test_unreachable_peer_is_unknown_never_healthy_and_uses_ordinary_ssh(self):
        seen_cmds = []

        def fake_run(cmd, **_kwargs):
            seen_cmds.append(cmd)
            return SimpleNamespace(
                returncode=255,
                stdout="",
                stderr="ssh: connect to host 100.98.41.63 port 22: Connection refused\n",
            )

        with tempfile.TemporaryDirectory() as root:
            prom = Path(root) / "fleet-host.prom"
            prom.write_text(HEALTHY_PROM)
            report = fleet_health.collect_report(
                {"alpha": "100.80.210.20", "epsilon": "100.98.41.63"},
                local_host="alpha",
                local_only=False,
                metrics_path=str(prom),
                now=NOW,
                run=fake_run,
            )
            text = fleet_health.format_text(report)

        self.assertEqual(len(seen_cmds), 1)
        self.assertIn("100.98.41.63", seen_cmds[0])
        self.assertFalse(any(arg.startswith("root@") for arg in seen_cmds[0]))

        self.assertEqual(report["status"], "unknown")
        by_host = {h["host"]: h for h in report["hosts"]}
        self.assertEqual(by_host["alpha"]["status"], "healthy")
        self.assertEqual(by_host["epsilon"]["status"], "unknown")
        self.assertFalse(by_host["epsilon"]["reachable"])
        self.assertIn("unreachable:", by_host["epsilon"]["issues"][0])
        self.assert_text_matches_json(report, text)

    def test_stale_missing_and_never_backed_up_are_unknown_never_healthy(self):
        with tempfile.TemporaryDirectory() as root:
            stale_path = Path(root) / "stale.prom"
            stale_path.write_text(STALE_PROM)
            stale_report = fleet_health.collect_report(
                {"alpha": "100.80.210.20"},
                local_host="alpha",
                local_only=True,
                metrics_path=str(stale_path),
                now=NOW,
            )
            self.assertEqual(stale_report["status"], "unknown")
            self.assertTrue(stale_report["hosts"][0]["stale"])
            self.assert_text_matches_json(
                stale_report, fleet_health.format_text(stale_report)
            )

            missing_report = fleet_health.collect_report(
                {"alpha": "100.80.210.20"},
                local_host="alpha",
                local_only=True,
                metrics_path=str(Path(root) / "does-not-exist.prom"),
                now=NOW,
            )
            self.assertEqual(missing_report["status"], "unknown")
            self.assertEqual(missing_report["hosts"][0]["issues"], ["metrics missing"])
            self.assert_text_matches_json(
                missing_report, fleet_health.format_text(missing_report)
            )

            never_path = Path(root) / "never.prom"
            never_path.write_text(NEVER_BACKED_UP_PROM)
            never_report = fleet_health.collect_report(
                {"alpha": "100.80.210.20"},
                local_host="alpha",
                local_only=True,
                metrics_path=str(never_path),
                now=NOW,
            )
            self.assertEqual(never_report["status"], "unknown")
            self.assertTrue(never_report["hosts"][0]["reboot_required"])
            self.assertEqual(never_report["hosts"][0]["backup"]["status"], "unknown")
            self.assert_text_matches_json(
                never_report, fleet_health.format_text(never_report)
            )

    def test_local_mode_makes_no_ssh_calls(self):
        def forbidden_run(*_args, **_kwargs):
            self.fail("SSH must not be called in --local mode")

        with tempfile.TemporaryDirectory() as root:
            root_path = Path(root)
            prom = root_path / "fleet-host.prom"
            prom.write_text(HEALTHY_PROM)
            hosts_file = root_path / "hosts.json"
            hosts_file.write_text(
                json.dumps(
                    {
                        "alpha": "100.80.210.20",
                        "epsilon": "100.98.41.63",
                        "pi": "100.75.79.3",
                    }
                )
            )

            report = fleet_health.collect_report(
                json.loads(hosts_file.read_text()),
                local_host="alpha",
                local_only=True,
                metrics_path=str(prom),
                now=NOW,
                run=forbidden_run,
            )
            self.assertEqual(len(report["hosts"]), 1)
            self.assertEqual(report["hosts"][0]["source"], "local")

            ssh_called = root_path / "ssh-was-called"
            fake_ssh = root_path / "fake-ssh"
            fake_ssh.write_text(f"#!/bin/sh\necho called > {ssh_called}\nexit 99\n")
            fake_ssh.chmod(fake_ssh.stat().st_mode | stat.S_IXUSR)

            env = {
                **os.environ,
                "FLEET_HEALTH_LOCAL_HOST": "alpha",
                "FLEET_HEALTH_METRICS_PATH": str(prom),
                "FLEET_HEALTH_NOW": str(NOW),
                "FLEET_HEALTH_SSH_BIN": str(fake_ssh),
            }
            for extra_args in (
                ["--local"],
                ["--local", "--json"],
                ["--json", "--local"],
            ):
                result = subprocess.run(
                    [
                        sys.executable,
                        str(SCRIPT_PATH),
                        "--hosts-file",
                        str(hosts_file),
                        *extra_args,
                    ],
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertFalse(ssh_called.exists())

    def test_cli_text_and_json_agree_across_fleet_fixtures(self):
        with tempfile.TemporaryDirectory() as root:
            root_path = Path(root)
            local_prom = root_path / "local.prom"
            local_prom.write_text(HEALTHY_PROM)
            pi_prom = root_path / "pi.prom"
            pi_prom.write_text(FAILED_BACKUP_PROM)
            hosts_file = root_path / "hosts.json"
            hosts_file.write_text(
                json.dumps(
                    {
                        "alpha": "100.80.210.20",
                        "pi": "100.75.79.3",
                        "epsilon": "100.98.41.63",
                    }
                )
            )
            fake_ssh = root_path / "fake-ssh"
            fake_ssh.write_text(
                "#!/bin/sh\n"
                'for arg in "$@"; do\n'
                '  case "$arg" in\n'
                f'    100.75.79.3) cat "{pi_prom}"; exit 0 ;;\n'
                '    100.98.41.63) echo "ssh: connect to host 100.98.41.63: No route to host" >&2; exit 255 ;;\n'
                "  esac\n"
                "done\n"
                "exit 255\n"
            )
            fake_ssh.chmod(fake_ssh.stat().st_mode | stat.S_IXUSR)

            env = {
                **os.environ,
                "FLEET_HEALTH_LOCAL_HOST": "alpha",
                "FLEET_HEALTH_METRICS_PATH": str(local_prom),
                "FLEET_HEALTH_NOW": str(NOW),
                "FLEET_HEALTH_SSH_BIN": str(fake_ssh),
            }
            text_res = subprocess.run(
                [sys.executable, str(SCRIPT_PATH), "--hosts-file", str(hosts_file)],
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            json_res = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPT_PATH),
                    "--hosts-file",
                    str(hosts_file),
                    "--json",
                ],
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )

        self.assertEqual(text_res.returncode, 1)
        self.assertEqual(json_res.returncode, 1)
        report = json.loads(json_res.stdout)
        self.assertEqual(report["status"], "unhealthy")
        by_host = {h["host"]: h for h in report["hosts"]}
        self.assertEqual(by_host["alpha"]["status"], "healthy")
        self.assertEqual(by_host["pi"]["status"], "unhealthy")
        self.assertEqual(by_host["pi"]["backup"]["status"], "failed")
        self.assertEqual(by_host["epsilon"]["status"], "unknown")
        self.assertFalse(by_host["epsilon"]["reachable"])
        self.assert_text_matches_json(report, text_res.stdout)

    def test_invalid_argument_exits_2(self):
        with patch.object(sys, "stderr", io.StringIO()):
            self.assertEqual(fleet_health.main(["--bogus"]), 2)


unittest.main()
