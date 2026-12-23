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

resource "cloudflare_zero_trust_access_service_token" "paperless_mobile" {
  account_id = var.cf_account_id
  name       = "Paperless Mobile"
  duration   = "8760h"
}

resource "cloudflare_zero_trust_access_policy" "paperless_mobile" {
  account_id = var.cf_account_id
  name       = "Paperless Mobile"
  decision   = "non_identity"
  include    = [{ service_token = { token_id = cloudflare_zero_trust_access_service_token.paperless_mobile.id } }]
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
  # Keep native clients working until the phone and web UI have both been tested.
  policies = each.key == "${var.services.paperless.hostname}/api/*" ? [
    { id = cloudflare_zero_trust_access_policy.paperless_mobile.id, precedence = 1 },
    { id = cloudflare_zero_trust_access_policy.public.id, precedence = 2 },
  ] : [{ id = cloudflare_zero_trust_access_policy.public.id, precedence = 1 }]
}

resource "cloudflare_zero_trust_access_application" "service" {
  for_each         = var.enable_service_access ? local.protected_services : {}
  account_id       = var.cf_account_id
  name             = each.value.hostname
  type             = "self_hosted"
  domain           = each.value.hostname
  policies         = [{ id = cloudflare_zero_trust_access_policy.admin.id, precedence = 1 }]
  session_duration = contains(var.mfa_services, each.key) ? "4h" : "24h"
  mfa_config = contains(var.mfa_services, each.key) ? {
    allowed_authenticators = ["totp", "security_key"]
    mfa_disabled           = false
    session_duration       = "4h"
  } : null

  depends_on = [cloudflare_zero_trust_access_application.bypass]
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
