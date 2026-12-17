import asyncio
import sys
from types import ModuleType, SimpleNamespace
import unittest
from unittest.mock import patch


def _load_device_tracker():
    ha = ModuleType("homeassistant")
    dt = ModuleType("homeassistant.components.device_tracker")

    class ScannerEntity:
        hass = None
        entity_id = None

        @property
        def available(self):
            return self._attr_available

        @property
        def name(self):
            return self._attr_name

        @property
        def mac_address(self):
            return self._attr_mac_address

        def async_write_ha_state(self):
            pass

    dt.ScannerEntity = ScannerEntity
    core = ModuleType("homeassistant.core")
    core.callback = lambda fn: fn
    helpers = ModuleType("homeassistant.helpers")
    er = ModuleType("homeassistant.helpers.entity_registry")
    dr = ModuleType("homeassistant.helpers.device_registry")
    dr.DeviceInfo = lambda **kw: kw
    ev = ModuleType("homeassistant.helpers.event")
    ev.async_track_time_interval = lambda hass, cb, interval: cb
    helpers.entity_registry = er
    helpers.device_registry = dr
    helpers.event = ev
    mods = {
        "homeassistant": ha,
        "homeassistant.components": ModuleType("homeassistant.components"),
        "homeassistant.components.device_tracker": dt,
        "homeassistant.core": core,
        "homeassistant.helpers": helpers,
        "homeassistant.helpers.entity_registry": er,
        "homeassistant.helpers.device_registry": dr,
        "homeassistant.helpers.event": ev,
    }
    sys.modules.pop("custom_components.lan_presence.device_tracker", None)
    with patch.dict(sys.modules, mods):
        import custom_components.lan_presence.device_tracker as mod

        return mod, er


class DeviceTrackerTest(unittest.TestCase):
    def test_known_lan_entities_survive_without_tplink_registry(self):
        mod, er = _load_device_tracker()
        mac = "3a:e3:8e:34:1b:9f"
        existing = SimpleNamespace(
            domain="device_tracker",
            platform="lan_presence",
            unique_id=mac,
            entity_id="device_tracker.lan_bruni",
            name="Bruni",
            original_name="Bruni",
            labels=set(),
            disabled_by=None,
        )

        class FakeRegistry:
            entities = {existing.entity_id: existing}

            def async_get_entity_id(self, domain, platform, unique_id):
                return existing.entity_id if unique_id == mac else None

        events = []

        class FakeHass:
            bus = SimpleNamespace(async_fire=lambda et, data: events.append((et, data)))

            async def async_add_executor_job(self, fn):
                return fn()

        callbacks = []
        added = []
        entry = SimpleNamespace(async_on_unload=lambda cb: callbacks.append(cb))
        snapshots = [{}, {mac: True}]

        with (
            patch.object(er, "async_get", return_value=FakeRegistry(), create=True),
            patch.object(mod, "read_snapshot", side_effect=snapshots),
        ):
            asyncio.run(mod.async_setup_entry(FakeHass(), entry, added.extend))
            self.assertEqual(len(added), 1)
            self.assertEqual(added[0].name, "Bruni")
            self.assertTrue(added[0].available)
            self.assertFalse(added[0].is_connected)

            # Returning home emits device_online (not new_device) with the saved name.
            asyncio.run(callbacks[0]())
            self.assertTrue(added[0].is_connected)
            self.assertEqual(
                events,
                [
                    (
                        "lan_presence_device_online",
                        {"mac_address": "3A-E3-8E-34-1B-9F", "hostname": "Bruni"},
                    )
                ],
            )


if __name__ == "__main__":
    unittest.main()
