import ipaddress
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import scan
from custom_components.lan_presence.mac import from_legacy_unique_id, visitor_key

PHONE = "02:00:00:00:00:01"


class ScanTest(unittest.TestCase):
    def test_visitor_key_matches_existing_state_after_registry_migration(self):
        mac = from_legacy_unique_id("router_tplink_router_02-AB-CD-00-00-01")
        self.assertEqual(mac, "02:ab:cd:00:00:01")
        self.assertEqual(visitor_key(mac), "02-AB-CD-00-00-01")

    def test_uses_default_gateway_subnet_after_renumbering(self):
        for third_octet in (0, 1):
            with self.subTest(third_octet=third_octet):
                gateway = f"192.168.{third_octet}.1"
                source = f"192.168.{third_octet}.4/24"
                routes = [{"dev": "tailscale0"}, {"dev": "enp1s0", "gateway": gateway}]
                links = [
                    {
                        "ifname": "enp1s0",
                        "flags": ["UP", "BROADCAST"],
                        "addr_info": [{"local": source.split("/")[0], "prefixlen": 24}],
                    }
                ]
                with patch.object(
                    scan, "command", side_effect=map(json.dumps, (routes, links))
                ):
                    self.assertEqual(
                        scan.scan_lan(),
                        ("enp1s0", ipaddress.IPv4Interface(source), gateway),
                    )

    def test_proxy_arp_does_not_hide_a_real_reply(self):
        router = "02:00:00:00:00:02"
        replies = f"192.168.1.1 {router}\n192.168.1.42 {PHONE}\n192.168.1.42 {router}\n"
        source = ipaddress.IPv4Interface("192.168.1.4/24")
        with patch.object(scan, "command", return_value=replies) as command:
            self.assertEqual(scan.arp_replies("eth0", source, "192.168.1.1"), {PHONE})
            self.assertEqual(command.call_args.args[-1], "192.168.1.0/24")

    def test_gateway_failure_does_not_produce_an_empty_scan(self):
        with patch.object(scan, "command", return_value=""):
            with self.assertRaisesRegex(RuntimeError, "gateway did not answer"):
                scan.arp_replies(
                    "eth0", ipaddress.IPv4Interface("192.168.1.4/24"), "192.168.1.1"
                )

    def test_ten_consecutive_misses_then_return(self):
        network = ["eth0", "192.168.1.0/24"]
        current = scan.snapshot({}, {PHONE}, network, 0)
        for i in range(1, 11):
            current = scan.snapshot(current, set(), network, i * 30)
            self.assertEqual(current["devices"][PHONE], i)
        current = scan.snapshot(current, {PHONE}, network, 330)
        self.assertEqual(current["devices"][PHONE], 0)

    def test_outage_or_subnet_change_restarts_away_debounce(self):
        network = ["eth0", "192.168.1.0/24"]
        previous = {"sampled_at": 60, "network": network, "devices": {PHONE: 9}}
        self.assertEqual(
            scan.snapshot(previous, set(), network, 300)["devices"][PHONE], 1
        )
        network = ["eth0", "192.168.0.0/24"]
        self.assertEqual(
            scan.snapshot(previous, set(), network, 90)["devices"][PHONE], 1
        )

    def test_interrupted_publish_keeps_previous_snapshot_readable(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / "snapshot.json"
            previous = {
                "sampled_at": 0,
                "network": ["eth0", "192.168.1.0/24"],
                "devices": {},
            }
            path.write_text(json.dumps(previous))
            source = ipaddress.IPv4Interface("192.168.1.4/24")
            with (
                patch.object(scan, "SNAPSHOT", path),
                patch.object(
                    scan, "scan_lan", return_value=("eth0", source, "192.168.1.1")
                ),
                patch.object(scan, "arp_replies", return_value={PHONE}),
                patch.object(scan.time, "time", return_value=30),
                patch.object(Path, "replace", side_effect=OSError("interrupted")),
            ):
                with self.assertRaisesRegex(OSError, "interrupted"):
                    scan.main()
            self.assertEqual(json.loads(path.read_text()), previous)
            self.assertEqual(
                json.loads(path.with_suffix(".tmp").read_text())["devices"], {PHONE: 0}
            )


if __name__ == "__main__":
    unittest.main()
