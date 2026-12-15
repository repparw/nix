locals {
  tunnel_imports = var.remote_tunnel_id == null ? {} : { epsilon = var.remote_tunnel_id }
  origin         = "https://127.0.0.1:8443"
  tunnel_ingress = concat(
    [
      for route in local.bypass_routes : {
        hostname = route.hostname
        path     = "^${replace(replace(route.path, ".", "\\."), "*", ".*")}$"
        service  = local.origin
        origin_request = {
          origin_server_name = route.hostname
        }
      }
    ],
    [
      for name, service in var.services : {
        hostname = service.hostname
        service  = local.origin
        origin_request = {
          origin_server_name = service.hostname
          access = service.auth == "bypass" ? null : {
            required  = true
            team_name = var.cf_team_name
            aud_tag   = [try(cloudflare_zero_trust_access_application.service[name].aud, null)]
          }
        }
      }
    ],
    [{ service = "http_status:404" }],
  )
}

import {
  for_each = local.tunnel_imports
  to       = cloudflare_zero_trust_tunnel_cloudflared.edge[each.key]
  id       = "${var.cf_account_id}/${each.value}"
}

import {
  for_each = local.tunnel_imports
  to       = cloudflare_zero_trust_tunnel_cloudflared_config.edge[each.key]
  id       = "${var.cf_account_id}/${each.value}"
}

resource "cloudflare_zero_trust_tunnel_cloudflared" "edge" {
  for_each   = local.tunnel_imports
  account_id = var.cf_account_id
  name       = "epsilon-edge"
  config_src = "cloudflare"

  lifecycle {
    prevent_destroy = true
  }
}

resource "cloudflare_zero_trust_tunnel_cloudflared_config" "edge" {
  for_each   = local.tunnel_imports
  account_id = var.cf_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.edge[each.key].id

  config = {
    ingress = local.tunnel_ingress
  }

  lifecycle {
    prevent_destroy = true
    precondition {
      condition     = var.enable_service_access
      error_message = "Enable and verify the self-hosted Access applications before adopting the remote tunnel."
    }
  }
}
