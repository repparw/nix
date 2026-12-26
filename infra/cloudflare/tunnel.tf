locals {
  remote_tunnels = var.enable_remote_tunnel ? { epsilon = "epsilon-edge-remote" } : {}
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
        path     = name == "mcp" ? "^/tasks/mcp$" : null
        service  = local.origin
        origin_request = {
          origin_server_name = service.hostname
          access = service.auth == "bypass" ? null : {
            required  = true
            team_name = var.cf_team_name
            aud_tag   = [try(name == "mcp" ? cloudflare_zero_trust_access_application.tasks_mcp[0].aud : cloudflare_zero_trust_access_application.service[name].aud, null)]
          }
        }
      }
    ],
    [{ service = "http_status:404" }],
  )
}

resource "cloudflare_zero_trust_tunnel_cloudflared" "edge" {
  for_each   = local.remote_tunnels
  account_id = var.cf_account_id
  name       = each.value
  config_src = "cloudflare"

  lifecycle {
    prevent_destroy = true
  }
}

resource "cloudflare_zero_trust_tunnel_cloudflared_config" "edge" {
  for_each   = local.remote_tunnels
  account_id = var.cf_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.edge[each.key].id

  config = {
    ingress = local.tunnel_ingress
  }

  lifecycle {
    prevent_destroy = true
    precondition {
      condition     = var.enable_service_access
      error_message = "Enable and verify the self-hosted Access applications before creating the remote tunnel."
    }
  }
}
