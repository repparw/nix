resource "tplink_dhcp_server" "lan" {
  enabled = true
}

locals {
  radios = { "2g" = "20", "5g" = "80" }
  networks = {
    host_2g  = { enabled = true, security = "wpa2_wpa3" }
    host_5g  = { enabled = true, security = "wpa2_wpa3" }
    iot_2g   = { enabled = true, security = "wpa2", hidden = true }
    iot_5g   = { enabled = false }
    guest_2g = { enabled = false }
    guest_5g = { enabled = false }
  }
}

resource "tplink_wireless_radio" "band" {
  for_each = local.radios

  band             = each.key
  channel          = "auto"
  channel_width    = each.value
  transmit_power   = "high"
  airtime_fairness = false
  mu_mimo          = each.key == "5g"
}

resource "tplink_wireless_network" "wifi" {
  for_each = local.networks

  network  = each.key
  enabled  = each.value.enabled
  security = lookup(each.value, "security", null)
  hidden   = lookup(each.value, "hidden", null)
}
