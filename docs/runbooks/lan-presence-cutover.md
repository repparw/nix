---
type: Runbook
title: Switch Home Assistant presence to Pi
description: Verify Pi's LAN trackers, switch Home Assistant consumers, and roll back if needed.
when: Read before disabling TP-Link Router presence polling in Home Assistant.
resource: modules/aspects/services/homeassistant.nix
tags: [runbook, homeassistant, presence, pi]
---

# Switch Home Assistant presence to Pi

## Verify the new trackers before changing consumers

1. Deploy the change to Pi through the [fleet controller](fleet-operations.md#controller-deployment-and-recovery).
2. Check the timer and scan log on Pi.

   ```sh
   systemctl list-timers lan-presence.timer
   journalctl -u lan-presence.service -n 10 --no-pager
   ```

3. In Home Assistant, add **Pi LAN Presence** under **Settings → Devices & services**. Keep the TP-Link Router integration enabled during validation.
4. In **Developer tools → States**, find the new trackers by their `mac_address` attribute. Check the equivalents of `device_tracker.s23u_3`, `device_tracker.redmi_note_14_pro`, and `device_tracker.bruni`. Expected IDs start with `device_tracker.lan_`. Use the IDs assigned by HA if a name is already taken.
5. Verify the phones report `home` on Wi-Fi, including while locked. Disconnect a test phone from Wi-Fi and verify that it reports `not_home` after about five minutes. Reconnect and verify that it reports `home` on the next scan.
6. Verify that a test guest phone is visible from Pi. This requires guest clients to share Pi's IPv4 broadcast domain without client isolation. Check whether an SSID or AP-mode change rotates the phone's private MAC before reusing a person assignment.

## Switch the consumers

1. Back up HA's `automations.yaml` and `packages/tplink_visitors.yaml`. Record the current trackers for both people. Keep the existing visitor state JSON. New trackers copy labels and display names from the TP-Link entity registry on first registration.
2. For `person.ulises`, replace `device_tracker.s23u_3` with its LAN equivalent. Keep `device_tracker.s23u` and `device_tracker.watch5_pro`. Leave automation `1773889609836` pointed at `person.ulises`.
3. For `person.bruno`, replace `device_tracker.redmi_note_14_pro` with its LAN equivalent. In `packages/tplink_visitors.yaml`, change the **People Bruno** icon template to use the LAN equivalent of `device_tracker.bruni`.
4. In the same package, replace the executable prefix for all eight `tptk_*` shell commands with `/etc/lan-presence/visitor`. The prefix includes the old `env PYTHONPATH=…`, Python binary, and `/var/lib/hass/scripts/tplink_visitors.py`. Keep the subcommands, arguments, and templates.
5. Change the event triggers on `tplink_visitor_arrival`, `tplink_visitor_departure`, and `tplink_visitor_new_device` to `lan_presence_device_online`, `lan_presence_device_offline`, and `lan_presence_new_device`, respectively. Keep the automation IDs. In `automations.yaml`, edit the existing top-level list items in place. The test, daily review, and notification reply automations use the migrated shell commands.
6. Run **Check configuration** in HA and restart HA. Confirm both people still report correctly. Use the visitor test button, then check a guest arrival, naming reply, ignore action, and daily review with test devices.
7. Disable the TP-Link Router integration in **Devices & services**. Confirm a router admin session stays open past several former polling intervals. Keep the disabled entry available for rollback until the new trackers have proven reliable.

## Roll back

Re-enable the TP-Link Router entry. Restore the previous trackers for both people and both YAML backups. Check the configuration and restart HA. Keep the visitor state JSON so prior visits and naming decisions remain available.
