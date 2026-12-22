mock_provider "tplink" {}

variables {
  router_password   = "mock"
  dhcp_reservations = {}
  port_forwards     = {}
}

run "inventory_only" {
  command = plan

  assert {
    condition     = length(data.tplink_wireless_radio.current) == 2 && length(data.tplink_wireless_network.current) == 6
    error_message = "Expected both bands and all six networks."
  }

  assert {
    condition = alltrue([
      for settings in [
        tplink_dhcp_server.current, tplink_access_control.current,
        tplink_device_isolation.current, tplink_vpn_client.current,
        tplink_vpn_server.current, tplink_vpn_client_device.current,
        tplink_blocked_device.current, tplink_wireless_radio.current,
        tplink_wireless_network.current
      ] : length(settings) == 0
    ])
    error_message = "No settings should be managed without a reviewed baseline."
  }
}
