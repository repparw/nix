locals {
  session_durations = {
    one_factor = "24h"
    two_factor = "4h"
  }
  protected_services = {
    for name, service in var.services : name => service if contains(keys(local.session_durations), service.auth)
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

resource "cloudflare_zero_trust_access_identity_provider" "google" {
  account_id = var.cf_account_id
  name       = "Google"
  type       = "google"
  config = {
    client_id     = var.google_client_id
    client_secret = var.google_client_secret
  }
}

resource "cloudflare_zero_trust_access_identity_provider" "cloudflare_account" {
  account_id = var.cf_account_id
  name       = "Cloudflare Account"
  type       = "cloudflare"
  config = {
    restrict_to_account_members = true
  }
}

resource "cloudflare_zero_trust_access_policy" "admin" {
  account_id = var.cf_account_id
  name       = "Fleet admin"
  decision   = "allow"
  include    = [{ email = { email = "ubritos@gmail.com" } }]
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
  for_each   = var.enable_service_access ? local.protected_services : {}
  account_id = var.cf_account_id
  name       = each.value.hostname
  type       = "self_hosted"
  domain     = each.value.hostname
  allowed_idps = [
    cloudflare_zero_trust_access_identity_provider.google.id,
    cloudflare_zero_trust_access_identity_provider.cloudflare_account.id,
  ]
  policies         = [{ id = cloudflare_zero_trust_access_policy.admin.id, precedence = 1 }]
  session_duration = local.session_durations[each.value.auth]
  mfa_config = each.value.auth == "two_factor" ? {
    allowed_authenticators = ["totp", "security_key"]
    mfa_disabled           = false
    session_duration       = local.session_durations[each.value.auth]
  } : null

  depends_on = [cloudflare_zero_trust_access_application.bypass]
}

resource "cloudflare_zero_trust_access_application" "homeassistant" {
  account_id                = var.cf_account_id
  name                      = "homeassistant"
  type                      = "saas"
  allowed_idps              = [cloudflare_zero_trust_access_identity_provider.google.id]
  auto_redirect_to_identity = true
  policies                  = [{ id = cloudflare_zero_trust_access_policy.admin.id, precedence = 1 }]
  saas_app = {
    auth_type                        = "oidc"
    redirect_uris                    = ["https://${var.services.homeassistant.hostname}/auth/oidc/callback"]
    grant_types                      = ["authorization_code_with_pkce"]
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
