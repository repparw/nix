mock_provider "cloudflare" {}

variables {
  cf_account_id               = "0123456789abcdef0123456789abcdef"
  cf_team_name                = "repparw"
  google_idp_id               = "11111111-2222-3333-4444-555555555555"
  state_encryption_passphrase = "disposable-test-passphrase-not-secret"
}

run "stage1_policies_and_ha_oidc" {
  command = plan

  variables {
    enable_service_access = false
    remote_tunnel_id      = null
  }

  assert {
    condition     = cloudflare_zero_trust_access_policy.admin.decision == "allow"
    error_message = "Admin policy must use decision allow (deny-by-default for everyone else)."
  }

  assert {
    condition     = cloudflare_zero_trust_access_policy.public.decision == "bypass"
    error_message = "Public path bypass policy must use decision bypass."
  }

  assert {
    condition     = cloudflare_zero_trust_access_application.homeassistant.type == "saas" && cloudflare_zero_trust_access_application.homeassistant.saas_app.auth_type == "oidc"
    error_message = "Home Assistant must be a generic OIDC SaaS application."
  }

  assert {
    condition     = cloudflare_zero_trust_access_application.homeassistant.allowed_idps == toset(["11111111-2222-3333-4444-555555555555"]) && cloudflare_zero_trust_access_application.homeassistant.auto_redirect_to_identity == true
    error_message = "Home Assistant OIDC must be pinned exclusively to the Google IdP."
  }

  assert {
    condition     = cloudflare_zero_trust_access_application.homeassistant.saas_app.grant_types == tolist(["authorization_code_with_pkce"]) && cloudflare_zero_trust_access_application.homeassistant.saas_app.allow_pkce_without_client_secret == false
    error_message = "Home Assistant OIDC must require authorization_code_with_pkce with a client secret."
  }

  assert {
    condition     = length(cloudflare_zero_trust_access_application.service) == 0 && length(cloudflare_zero_trust_access_application.bypass) == 0
    error_message = "Stage 1 must not create self-hosted service or bypass Access applications."
  }

  assert {
    condition     = length(cloudflare_zero_trust_tunnel_cloudflared.edge) == 0 && length(cloudflare_zero_trust_tunnel_cloudflared_config.edge) == 0
    error_message = "Stage 1 must not adopt the remote tunnel."
  }
}

run "stage2_default_one_factor_and_tight_bypasses" {
  command = plan

  variables {
    enable_service_access = true
    remote_tunnel_id      = null
  }

  assert {
    condition = toset(keys(cloudflare_zero_trust_access_application.service)) == toset([
      "market-desk",
      "miniflux",
      "paperless",
      "prowlarr",
      "wealthfolio",
    ])
    error_message = "Protected Access apps must match only protected services and exclude jellyfin and bypass routes."
  }

  assert {
    condition     = !contains(keys(var.services), "jellyfin")
    error_message = "Jellyfin must remain excluded from Cloudflare tunnel inputs."
  }

  assert {
    condition = alltrue([
      for _, app in cloudflare_zero_trust_access_application.service :
      app.allowed_idps == toset(["11111111-2222-3333-4444-555555555555"]) && app.auto_redirect_to_identity == true
    ])
    error_message = "Every protected service must allow only the Google IdP (no Cloudflare Account IdP or One-Time PIN)."
  }

  assert {
    condition = alltrue([
      for _, app in cloudflare_zero_trust_access_application.service :
      app.session_duration == "24h" && app.mfa_config == null
    ])
    error_message = "By default, all protected services (including market-desk and wealthfolio) must use one-factor 24h Google allowlist."
  }

  assert {
    condition = toset(keys(cloudflare_zero_trust_access_application.bypass)) == toset([
      "paper.repparw.com/accounts/login/",
      "paper.repparw.com/api/*",
      "paper.repparw.com/share/*",
      "portfolio.repparw.com/api/v1/auth/status",
      "prowlarr.repparw.com/ping",
      "rss.repparw.com/healthcheck",
      "rss.repparw.com/v1/*",
    ])
    error_message = "Bypass Access apps must include only verified active healthcheck, share, and API paths."
  }
}

run "stage2_tunnel_ingress_order_and_audiences" {
  command = apply

  variables {
    enable_service_access = true
    remote_tunnel_id      = null
  }

  assert {
    condition     = length(local.tunnel_ingress) == length(local.bypass_routes) + length(var.services) + 1
    error_message = "Tunnel ingress must contain all bypass rules, all service rules, and the 404 catch-all."
  }

  assert {
    condition = alltrue([
      for idx in range(length(local.bypass_routes)) :
      try(local.tunnel_ingress[idx].path, null) != null && try(local.tunnel_ingress[idx].origin_request.access, null) == null
    ])
    error_message = "Bypass ingress rules must appear before hostname-wide rules and omit Access JWT enforcement."
  }

  assert {
    condition = alltrue([
      for name, service in local.protected_services : anytrue([
        for rule in slice(local.tunnel_ingress, length(local.bypass_routes), length(local.tunnel_ingress) - 1) :
        rule.hostname == service.hostname &&
        try(rule.origin_request.access.required, false) == true &&
        try(rule.origin_request.access.team_name, "") == var.cf_team_name &&
        try(rule.origin_request.access.aud_tag, []) == [cloudflare_zero_trust_access_application.service[name].aud]
      ])
    ])
    error_message = "Every protected service ingress rule must enforce its own Access application AUD tag."
  }

  assert {
    condition = alltrue([
      for _, service in var.services : service.auth != "bypass" || anytrue([
        for rule in slice(local.tunnel_ingress, length(local.bypass_routes), length(local.tunnel_ingress) - 1) :
        rule.hostname == service.hostname && try(rule.origin_request.access, null) == null
      ])
    ])
    error_message = "Bypass-auth services must not attach Access JWT enforcement to tunnel ingress."
  }

  assert {
    condition     = local.tunnel_ingress[length(local.tunnel_ingress) - 1].service == "http_status:404"
    error_message = "Tunnel ingress must terminate with an http_status:404 catch-all rule."
  }
}

run "stage2_selective_mfa_opt_in" {
  command = plan

  variables {
    enable_service_access = true
    remote_tunnel_id      = null
    mfa_services          = ["wealthfolio"]
  }

  assert {
    condition     = cloudflare_zero_trust_access_application.service["wealthfolio"].session_duration == "4h" && cloudflare_zero_trust_access_application.service["wealthfolio"].mfa_config.mfa_disabled == false && cloudflare_zero_trust_access_application.service["wealthfolio"].mfa_config.allowed_authenticators == tolist(["totp", "security_key"])
    error_message = "Opted-in mfa_services entry wealthfolio must enforce 4h sessions with TOTP/security_key MFA."
  }

  assert {
    condition     = cloudflare_zero_trust_access_application.service["market-desk"].session_duration == "24h" && cloudflare_zero_trust_access_application.service["market-desk"].mfa_config == null
    error_message = "Services not listed in mfa_services must remain one-factor without org-wide MFA."
  }
}

run "reject_unknown_mfa_service_key" {
  command = plan

  variables {
    enable_service_access = true
    remote_tunnel_id      = null
    mfa_services          = ["portfolio"]
  }

  expect_failures = [
    var.mfa_services,
  ]
}

run "reject_invalid_remote_tunnel_id" {
  command = plan

  variables {
    enable_service_access = true
    remote_tunnel_id      = "not-a-uuid"
  }

  expect_failures = [
    var.remote_tunnel_id,
  ]
}

run "stage2_rollback_disables_service_apps" {
  command = plan

  variables {
    enable_service_access = false
    remote_tunnel_id      = null
  }

  assert {
    condition     = length(cloudflare_zero_trust_access_application.service) == 0 && length(cloudflare_zero_trust_access_application.bypass) == 0 && length(cloudflare_zero_trust_tunnel_cloudflared_config.edge) == 0
    error_message = "Rollback via enable_service_access = false must remove service/bypass apps while leaving tunnel config untouched."
  }
}
