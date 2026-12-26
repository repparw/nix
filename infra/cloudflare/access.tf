locals {
  protected_auth_modes = ["one_factor", "two_factor"]
  protected_services = {
    for name, service in var.services : name => service if contains(local.protected_auth_modes, service.auth)
  }
  bypass_routes = flatten([
    for name, service in local.protected_services : [
      for path in service.bypass_paths : {
        hostname = service.hostname
        path     = path
      }
    ]
  ])
}

resource "cloudflare_zero_trust_access_policy" "admin" {
  account_id = var.cf_account_id
  name       = "Fleet admin"
  decision   = "allow"
  include    = [{ email = { email = var.admin_email } }]
}

resource "cloudflare_zero_trust_access_policy" "public" {
  account_id = var.cf_account_id
  name       = "Public path bypass"
  decision   = "bypass"
  include    = [{ everyone = {} }]
}

resource "cloudflare_zero_trust_access_application" "bypass" {
  for_each = {
    for route in local.bypass_routes : "${route.hostname}${route.path}" => route if var.enable_service_access
  }
  account_id           = var.cf_account_id
  name                 = each.key
  type                 = "self_hosted"
  domain               = each.key
  app_launcher_visible = false
  policies             = [{ id = cloudflare_zero_trust_access_policy.public.id, precedence = 1 }]
}

resource "cloudflare_zero_trust_access_application" "service" {
  for_each         = var.enable_service_access ? local.protected_services : {}
  account_id       = var.cf_account_id
  name             = each.value.hostname
  type             = "self_hosted"
  domain           = each.value.hostname
  policies         = [{ id = cloudflare_zero_trust_access_policy.admin.id, precedence = 1 }]
  session_duration = contains(var.mfa_services, each.key) ? "4h" : "24h"
  oauth_configuration = each.key == "mcp" ? {
    enabled = true
    dynamic_client_registration = {
      enabled                = false
      allow_any_on_localhost = false
      allow_any_on_loopback  = false
      allowed_uris           = []
    }
  } : null
  mfa_config = contains(var.mfa_services, each.key) ? {
    allowed_authenticators = ["totp", "security_key"]
    mfa_disabled           = false
    session_duration       = "4h"
  } : null

  depends_on = [cloudflare_zero_trust_access_application.bypass]
}

# A hostname-wide assertion would also be valid on sibling MCP paths.
# Only the Tasks application may issue assertions accepted by this backend.
resource "cloudflare_zero_trust_access_application" "tasks_mcp" {
  count                = var.enable_service_access && contains(keys(var.services), "mcp") ? 1 : 0
  account_id           = var.cf_account_id
  name                 = "Nextcloud Tasks MCP"
  type                 = "self_hosted"
  domain               = "${var.services.mcp.hostname}/tasks/mcp"
  app_launcher_visible = false
  policies             = [{ id = cloudflare_zero_trust_access_policy.admin.id, precedence = 1 }]
  session_duration     = "24h"
  oauth_configuration = {
    enabled = true
    dynamic_client_registration = {
      enabled                = length(var.tasks_mcp_redirect_uris) > 0
      allow_any_on_localhost = false
      allow_any_on_loopback  = false
      allowed_uris           = sort(tolist(var.tasks_mcp_redirect_uris))
    }
  }
}

output "tasks_mcp_access" {
  sensitive = true
  value = length(cloudflare_zero_trust_access_application.tasks_mcp) == 1 ? {
    owner    = var.admin_email
    issuer   = "https://${var.cf_team_name}.cloudflareaccess.com"
    audience = cloudflare_zero_trust_access_application.tasks_mcp[0].aud
  } : null
}

resource "cloudflare_zero_trust_access_application" "homeassistant" {
  account_id                = var.cf_account_id
  name                      = "homeassistant"
  type                      = "saas"
  allowed_idps              = [var.google_idp_id]
  auto_redirect_to_identity = true
  policies                  = [{ id = cloudflare_zero_trust_access_policy.admin.id, precedence = 1 }]
  saas_app = {
    auth_type                        = "oidc"
    redirect_uris                    = ["https://${var.services.homeassistant.hostname}/auth/oidc/callback"]
    grant_types                      = ["authorization_code"]
    scopes                           = ["openid", "email", "profile", "groups"]
    allow_pkce_without_client_secret = false
  }
}

output "homeassistant_oidc_client_id" {
  value = cloudflare_zero_trust_access_application.homeassistant.saas_app.client_id
}

output "homeassistant_oidc_client_secret" {
  value     = cloudflare_zero_trust_access_application.homeassistant.saas_app.client_secret
  sensitive = true
}

resource "cloudflare_zero_trust_access_application" "wealthfolio" {
  account_id = var.cf_account_id
  name       = "wealthfolio"
  type       = "saas"
  policies   = [{ id = cloudflare_zero_trust_access_policy.admin.id, precedence = 1 }]
  saas_app = {
    auth_type                        = "oidc"
    redirect_uris                    = ["https://${var.services.wealthfolio.hostname}/api/v1/auth/oidc/callback"]
    grant_types                      = ["authorization_code"]
    scopes                           = ["openid", "email", "profile"]
    allow_pkce_without_client_secret = false
  }
}

output "wealthfolio_oidc_issuer_url" {
  value = cloudflare_zero_trust_access_application.wealthfolio.saas_app.client_id != null ? "https://${var.cf_team_name}.cloudflareaccess.com/cdn-cgi/access/sso/oidc/${cloudflare_zero_trust_access_application.wealthfolio.saas_app.client_id}" : null
}

output "wealthfolio_oidc_client_id" {
  value = cloudflare_zero_trust_access_application.wealthfolio.saas_app.client_id
}

output "wealthfolio_oidc_client_secret" {
  value     = cloudflare_zero_trust_access_application.wealthfolio.saas_app.client_secret
  sensitive = true
}
