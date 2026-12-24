# Reads stay in the private plan/state. Do not expose household data as outputs.
data "tplink_router" "current" {}
data "tplink_devices" "current" {}
data "tplink_device_stats" "current" {}
data "tplink_dhcp_leases" "current" {}
data "tplink_dhcp_reservations" "current" {}
data "tplink_port_forwards" "current" {}
data "tplink_ethernet_ports" "current" {}
data "tplink_ipv6" "current" {}
data "tplink_mesh_nodes" "current" {}
data "tplink_mesh_clients" "current" {}
data "tplink_access_control" "current" {}
data "tplink_device_isolation" "current" {}
data "tplink_vpn_client" "current" {}
data "tplink_vpn_server" "current" {}

data "tplink_wireless_radio" "current" {
  for_each = setsubtract(keys(local.radios), keys(local.managed_radios))
  band     = each.key
}

data "tplink_wireless_network" "current" {
  for_each = setsubtract(keys(local.networks), keys(local.managed_networks))
  network  = each.key
}
