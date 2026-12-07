"""Translate between ARP MACs and the existing HA visitor identities."""

import re

MAC = re.compile(r"(?:[0-9a-f]{2}:){5}[0-9a-f]{2}")


def from_legacy_unique_id(unique_id):
    mac = unique_id.rsplit("_", 1)[-1].lower().replace("-", ":")
    return mac if MAC.fullmatch(mac) else None


def visitor_key(mac):
    return mac.upper().replace(":", "-")
