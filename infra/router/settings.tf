# Pin desired settings to a reviewed snapshot. Never derive resource arguments
# from live reads on every plan, which would silently accept out-of-band edits.
variable "router_settings" {
  description = "Private import baseline. Leave null until the inventory has been reviewed."
  type = object({
    dhcp_server      = bool
    access_control   = object({ enabled = bool, mode = string })
    device_isolation = bool
    vpn_client       = bool
    vpn_servers      = map(bool)
    vpn_devices      = map(bool)
    blocked_devices  = set(string)
    radios           = set(string)
    networks         = set(string)
  })
  default = null
}

locals {
  settings = var.router_settings == null ? {} : { router = var.router_settings }
}

resource "tplink_dhcp_server" "current" {
  for_each = local.settings

  enabled = each.value.dhcp_server

  lifecycle {
    prevent_destroy = true
  }
}

import {
  for_each = local.settings
  to       = tplink_dhcp_server.current[each.key]
  id       = each.key
}

resource "tplink_access_control" "current" {
  for_each = local.settings

  enabled = each.value.access_control.enabled
  mode    = each.value.access_control.mode

  lifecycle {
    prevent_destroy = true
  }
}

import {
  for_each = local.settings
  to       = tplink_access_control.current[each.key]
  id       = each.key
}

resource "tplink_device_isolation" "current" {
  for_each = local.settings

  enabled = each.value.device_isolation

  lifecycle {
    prevent_destroy = true
  }
}

import {
  for_each = local.settings
  to       = tplink_device_isolation.current[each.key]
  id       = each.key
}

resource "tplink_vpn_client" "current" {
  for_each = local.settings

  enabled = each.value.vpn_client

  lifecycle {
    prevent_destroy = true
  }
}

import {
  for_each = local.settings
  to       = tplink_vpn_client.current[each.key]
  id       = each.key
}

resource "tplink_vpn_server" "current" {
  for_each = try(var.router_settings.vpn_servers, {})

  protocol = each.key
  enabled  = each.value

  lifecycle {
    prevent_destroy = true
  }
}

import {
  for_each = try(var.router_settings.vpn_servers, {})
  to       = tplink_vpn_server.current[each.key]
  id       = each.key
}

resource "tplink_vpn_client_device" "current" {
  for_each = try(var.router_settings.vpn_devices, {})

  mac     = each.key
  enabled = each.value

  lifecycle {
    prevent_destroy = true
  }
}

import {
  for_each = try(var.router_settings.vpn_devices, {})
  to       = tplink_vpn_client_device.current[each.key]
  id       = each.key
}

resource "tplink_blocked_device" "current" {
  for_each = try(var.router_settings.blocked_devices, toset([]))

  mac = each.key

  lifecycle {
    prevent_destroy = true
  }
}

import {
  for_each = try(var.router_settings.blocked_devices, toset([]))
  to       = tplink_blocked_device.current[each.key]
  id       = each.key
}

resource "tplink_wireless_radio" "current" {
  for_each = try(var.router_settings.radios, toset([]))

  band = each.key

  lifecycle {
    prevent_destroy = true
  }
}

import {
  for_each = try(var.router_settings.radios, toset([]))
  to       = tplink_wireless_radio.current[each.key]
  id       = each.key
}

resource "tplink_wireless_network" "current" {
  for_each = try(var.router_settings.networks, toset([]))

  network = each.key

  lifecycle {
    prevent_destroy = true
  }
}

import {
  for_each = try(var.router_settings.networks, toset([]))
  to       = tplink_wireless_network.current[each.key]
  id       = each.key
}
