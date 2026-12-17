"""Publish a snapshot after a successful scan of Pi's IPv4 LAN."""

import ipaddress
import json
from pathlib import Path
import re
import subprocess
import time

SNAPSHOT = Path("/var/lib/lan-presence/snapshot.json")
MAC = re.compile(r"(?:[0-9a-f]{2}:){5}[0-9a-f]{2}")
MISSES_BEFORE_AWAY = 10
MAX_SAMPLE_GAP = 90


def command(*args):
    return subprocess.check_output(args, text=True, timeout=45)


def scan_lan():
    defaults = json.loads(command("ip", "-j", "-4", "route", "show", "default"))
    links = json.loads(
        command("ip", "-j", "-4", "address", "show", "up", "scope", "global")
    )
    for route in sorted(defaults, key=lambda route: route.get("metric", 0)):
        gateway = route.get("gateway")
        if not gateway:
            continue
        for link in links:
            if link["ifname"] != route.get("dev") or "BROADCAST" not in link["flags"]:
                continue
            for address in link["addr_info"]:
                source = ipaddress.IPv4Interface(
                    f"{address['local']}/{address['prefixlen']}"
                )
                if ipaddress.IPv4Address(gateway) in source.network:
                    return link["ifname"], source, gateway
    raise RuntimeError("No IPv4 default gateway on an active broadcast LAN")


def arp_replies(interface, source, gateway):
    if source.network.prefixlen < 20:
        raise RuntimeError("LAN exceeds the /20 scan limit")
    output = command(
        "arp-scan",
        "--quiet",
        "--plain",
        "--retry=3",
        "--timeout=500",
        "--bandwidth=512000",
        f"--interface={interface}",
        f"--arpspa={source.ip}",
        str(source.network),
    )
    replies = set()
    for line in output.splitlines():
        ip, mac = line.split()[:2]
        mac = mac.lower()
        if MAC.fullmatch(mac):
            replies.add((ip, mac))
    gateway_macs = {mac for ip, mac in replies if ip == gateway}
    if len(gateway_macs) != 1:
        raise RuntimeError("LAN gateway did not answer ARP with a single MAC")
    # Proxy ARP from the gateway cannot prove a client's presence.
    return {mac for _, mac in replies} - gateway_macs


def snapshot(previous, observed, network, now):
    consecutive = (
        previous.get("network") == network
        and 0 <= now - previous["sampled_at"] <= MAX_SAMPLE_GAP
    )
    devices = {}
    for mac, misses in previous.get("devices", {}).items():
        if misses < MISSES_BEFORE_AWAY:
            misses = misses + 1 if consecutive else 1
        devices[mac] = misses
    devices.update(dict.fromkeys(observed, 0))
    return {"sampled_at": now, "network": network, "devices": devices}


def main():
    interface, source, gateway = scan_lan()
    observed = arp_replies(interface, source, gateway)
    now = time.time()
    try:
        previous = json.loads(SNAPSHOT.read_text())
    except FileNotFoundError:
        previous = {}
    current = snapshot(previous, observed, [interface, str(source.network)], now)
    tmp = SNAPSHOT.with_suffix(".tmp")
    tmp.write_text(json.dumps(current) + "\n")
    tmp.replace(SNAPSHOT)
    print(f"Scanned {interface}: {len(observed)} responding clients")


if __name__ == "__main__":
    main()
