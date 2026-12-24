variable "manage_network" {
  description = "Adopt the existing DHCP server, radios and wireless networks after reviewing an import-only plan."
  type        = bool
  default     = false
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

  dhcp             = toset(var.manage_network ? ["router"] : [])
  managed_radios   = { for k, v in local.radios : k => v if var.manage_network }
  managed_networks = { for k, v in local.networks : k => v if var.manage_network }
}

resource "tplink_dhcp_server" "lan" {
  for_each = local.dhcp
  enabled  = true
}

import {
  for_each = local.dhcp
  to       = tplink_dhcp_server.lan[each.key]
  id       = each.key
}

resource "tplink_wireless_radio" "band" {
  for_each = local.managed_radios

  band             = each.key
  channel          = "auto"
  channel_width    = each.value
  transmit_power   = "high"
  airtime_fairness = false
  mu_mimo          = each.key == "5g"
}

import {
  for_each = local.managed_radios
  to       = tplink_wireless_radio.band[each.key]
  id       = each.key
}

resource "tplink_wireless_network" "wifi" {
  for_each = local.managed_networks

  network  = each.key
  enabled  = each.value.enabled
  security = lookup(each.value, "security", null)
  hidden   = lookup(each.value, "hidden", null)
}

import {
  for_each = local.managed_networks
  to       = tplink_wireless_network.wifi[each.key]
  id       = each.key
}
