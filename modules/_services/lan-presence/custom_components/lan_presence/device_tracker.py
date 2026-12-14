"""Expose stable MAC-keyed trackers and visitor transitions."""

from datetime import timedelta
import json
from pathlib import Path
import time

from homeassistant.components.device_tracker import ScannerEntity
from homeassistant.core import callback
from homeassistant.helpers import entity_registry as er
from homeassistant.helpers.device_registry import DeviceInfo
from homeassistant.helpers.event import async_track_time_interval

from . import DOMAIN
from .mac import from_legacy_unique_id, visitor_key

SNAPSHOT = Path("/var/lib/lan-presence/snapshot.json")
MISSES_BEFORE_AWAY = 10
MAX_SAMPLE_AGE = 90


def read_snapshot():
    try:
        data = json.loads(SNAPSHOT.read_text())
        if 0 <= time.time() - data["sampled_at"] <= MAX_SAMPLE_AGE:
            return {
                mac: misses < MISSES_BEFORE_AWAY
                for mac, misses in data["devices"].items()
            }
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return None


async def async_setup_entry(hass, entry, async_add_entities):
    registry = er.async_get(hass)
    known = {}
    for entity in registry.entities.values():
        if entity.domain != "device_tracker":
            continue
        if entity.platform == DOMAIN and entity.unique_id:
            known[entity.unique_id.lower()] = entity
        elif entity.platform == "tplink_router":
            mac = from_legacy_unique_id(entity.unique_id)
            if mac and mac not in known:
                known[mac] = entity
    trackers = {}
    previous = None

    async def refresh(_now=None):
        nonlocal previous
        current = await hass.async_add_executor_job(read_snapshot)
        for mac in known.keys() | (current or {}).keys():
            if mac not in trackers:
                existing = known.get(mac)
                tracker = trackers[mac] = LanTracker(mac, existing)
                if registry.async_get_entity_id("device_tracker", DOMAIN, mac) is None:
                    object_id = (
                        existing.entity_id.split(".", 1)[1] if existing else "device"
                    )
                    entity = registry.async_get_or_create(
                        "device_tracker",
                        DOMAIN,
                        mac,
                        config_entry=entry,
                        suggested_object_id=f"lan_{object_id}",
                        original_name=tracker.name,
                    )
                    if existing:
                        labels = set(existing.labels)
                        if existing.disabled_by:
                            labels.add("tptk_ignored")
                        if labels:
                            registry.async_update_entity(
                                entity.entity_id, labels=labels
                            )
                tracker.update_presence(current)
                async_add_entities([tracker])
            else:
                tracker = trackers[mac]
                if (
                    tracker.update_presence(current)
                    and tracker.hass is not None
                    and tracker.entity_id
                ):
                    tracker.async_write_ha_state()

        if current is None:
            return
        if previous is not None:
            for mac, home in current.items():
                if home == previous.get(mac, False):
                    continue
                if home and mac not in previous and mac not in known:
                    event = "new_device"
                else:
                    event = "device_online" if home else "device_offline"
                tracker = trackers[mac]
                hass.bus.async_fire(
                    f"{DOMAIN}_{event}",
                    {
                        "mac_address": visitor_key(mac),
                        "hostname": tracker.name,
                    },
                )
        previous = current

    await refresh()
    entry.async_on_unload(
        async_track_time_interval(hass, refresh, timedelta(seconds=10))
    )


class LanTracker(ScannerEntity):
    _attr_entity_registry_enabled_default = True
    _attr_should_poll = False
    _attr_device_info = DeviceInfo()
    _attr_available = False
    _is_connected = False

    def __init__(self, mac, legacy):
        self._attr_mac_address = mac
        self._attr_name = (
            (legacy.name or legacy.original_name or legacy.entity_id.split(".", 1)[1])
            if legacy
            else "Unknown device"
        )

    @property
    def is_connected(self):
        return self._is_connected

    @callback
    def update_presence(self, current):
        available = current is not None
        home = available and current.get(self.mac_address, False)
        changed = (available, home) != (self.available, self.is_connected)
        self._attr_available = available
        self._is_connected = home
        return changed
