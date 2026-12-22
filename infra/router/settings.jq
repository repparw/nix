# Read only a complete, write-free plan. Emit an HCL assignment suitable
# for appending to a staged copy of the private inventory.
def require($ok; $message):
  if $ok then . else error($message) end;

# OpenTofu stores refreshed data sources in prior_state. planned_values
# can omit every data source even when all reads succeeded.
def readings($kind):
  [.prior_state.values.root_module.resources[]
   | select(.mode == "data" and .type == ("tplink_" + $kind))
   | .values];

def one($kind):
  readings($kind) | require(length == 1; "Expected one " + $kind) | .[0];

def devices:
  require(all(.[]; .mac | test("^([0-9A-F]{2}-){5}[0-9A-F]{2}$")); "Invalid MAC")
  | sort_by(.mac) | require(length == (unique_by(.mac) | length); "Duplicate MAC");

require(.errored == false and
        all(.resource_changes[]?; .mode == "managed" and
            (.change.actions == ["no-op"] and .previous_address == null and .change.importing == null));
        "Review pending changes before staging settings")
| one("access_control") as $access
| one("vpn_client") as $client
| one("vpn_server") as $server
| {
    dhcp_server: one("router").lan_dhcp_enabled,
    access_control: {enabled: $access.enabled, mode: $access.mode},
    device_isolation: one("device_isolation").enabled,
    vpn_client: $client.enabled,
    vpn_servers: {openvpn: $server.openvpn_enabled, pptp: $server.pptp_enabled},
    vpn_devices: ($client.devices | devices | map({key: .mac, value: .enabled}) | from_entries),
    blocked_devices: ($access.blocked_devices | devices | map(.mac)),
    radios: (readings("wireless_radio") | map(.band) | sort),
    networks: (readings("wireless_network") | map(.network) | sort)
  }
| require(.radios == ["2g", "5g"]
          and .networks == ["guest_2g","guest_5g","host_2g","host_5g","iot_2g","iot_5g"]
          and (.access_control.mode == "blacklist" or .access_control.mode == "whitelist")
          and all((.dhcp_server, .access_control.enabled, .device_isolation, .vpn_client,
                   .vpn_servers[], .vpn_devices[]); type == "boolean");
          "Missing or invalid router settings")
| "router_settings = " + tojson
