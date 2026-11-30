"""Read Pi's host-side LAN presence snapshot."""

DOMAIN = "lan_presence"


async def async_setup_entry(hass, entry):
    await hass.config_entries.async_forward_entry_setups(entry, ["device_tracker"])
    return True


async def async_unload_entry(hass, entry):
    return await hass.config_entries.async_unload_platforms(entry, ["device_tracker"])
