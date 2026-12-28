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
    condition     = cloudflare_zero_trust_access_application.homeassistant.saas_app.grant_types == tolist(["authorization_code"]) && cloudflare_zero_trust_access_application.homeassistant.saas_app.allow_pkce_without_client_secret == false
    error_message = "Home Assistant OIDC must advertise authorization_code with a client secret for auth_oidc discovery compatibility."
  }

  assert {
    condition     = length(cloudflare_zero_trust_access_application.tasks_mcp) == 0 && length(cloudflare_zero_trust_access_application.service) == 0 && length(cloudflare_zero_trust_access_application.bypass) == 0
    error_message = "Stage 1 must not create self-hosted service or bypass Access applications."
  }

  assert {
    condition     = length(cloudflare_zero_trust_tunnel_cloudflared.edge) == 0 && length(cloudflare_zero_trust_tunnel_cloudflared_config.edge) == 0
    error_message = "Stage 1 must not create the remote tunnel."
  }
}

run "stage2_default_one_factor_and_tight_bypasses" {
  command = plan

  variables {
    enable_service_access = true
  }

  assert {
    condition = toset(keys(cloudflare_zero_trust_access_application.service)) == toset([
      "market-desk",
      "mcp",
      "miniflux",
      "paperless",
      "prowlarr",
      "wealthfolio",
    ])
    error_message = "Protected Access apps must match only protected services and exclude jellyfin and bypass routes."
  }

  assert {
    condition = alltrue([
      for name, app in cloudflare_zero_trust_access_application.service :
      name == "mcp" ? (
        app.oauth_configuration.enabled &&
        !app.oauth_configuration.dynamic_client_registration.enabled &&
        length(var.services[name].bypass_paths) == 0
      ) : app.oauth_configuration == null
    ])
    error_message = "Shared MCP discovery must not allow registration or bypasses."
  }

  assert {
    condition = (
      cloudflare_zero_trust_access_application.tasks_mcp[0].domain == "mcp.repparw.com/tasks/mcp" &&
      cloudflare_zero_trust_access_application.tasks_mcp[0].oauth_configuration.enabled &&
      !cloudflare_zero_trust_access_application.tasks_mcp[0].oauth_configuration.dynamic_client_registration.enabled
    )
    error_message = "Tasks must default to discovery without client registration."
  }

  assert {
    condition     = !contains(keys(var.services), "jellyfin")
    error_message = "Jellyfin must remain excluded from Cloudflare tunnel inputs."
  }

  assert {
    condition = alltrue([
      for _, app in cloudflare_zero_trust_access_application.service :
      app.allowed_idps == null && app.auto_redirect_to_identity == null
    ])
    error_message = "Self-hosted apps must inherit all configured Cloudflare Access IdPs (managed in Zero Trust dashboard)."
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
      "paper.repparw.com/api/*",
      "paper.repparw.com/share/*",
      "rss.repparw.com/v1/*",
    ])
    error_message = "Only API clients and Paperless share links may bypass Access."
  }
}

run "stage2_tunnel_ingress_order_and_audiences" {
  command = apply

  # The mock provider otherwise reuses a computed audience across applications.
  override_resource {
    target = cloudflare_zero_trust_access_application.tasks_mcp[0]
    values = { aud = "tasks-only-fixture" }
  }

  variables {
    enable_service_access = true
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
        (name == "mcp" ? (
          rule.path == "^/tasks/mcp$" &&
          cloudflare_zero_trust_access_application.tasks_mcp[0].aud != cloudflare_zero_trust_access_application.service[name].aud &&
          rule.origin_request.access.aud_tag == [cloudflare_zero_trust_access_application.tasks_mcp[0].aud] &&
          cloudflare_zero_trust_access_application.tasks_mcp[0].policies[0].id == cloudflare_zero_trust_access_policy.admin.id
        ) : (rule.path == null && rule.origin_request.access.aud_tag == [cloudflare_zero_trust_access_application.service[name].aud]))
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
    mfa_services          = ["portfolio"]
  }

  expect_failures = [
    var.mfa_services,
  ]
}

run "stage2_rollback_disables_service_apps" {
  command = plan

  variables {
    enable_service_access = false
  }

  assert {
    condition     = length(cloudflare_zero_trust_access_application.tasks_mcp) == 0 && length(cloudflare_zero_trust_access_application.service) == 0 && length(cloudflare_zero_trust_access_application.bypass) == 0 && length(cloudflare_zero_trust_tunnel_cloudflared_config.edge) == 0
    error_message = "Rollback via enable_service_access = false must remove service/bypass apps while leaving tunnel config untouched."
  }
}

run "parallel_remote_tunnel" {
  command = plan

  variables {
    enable_service_access = true
    enable_remote_tunnel  = true
  }

  assert {
    condition = (
      cloudflare_zero_trust_tunnel_cloudflared.edge["epsilon"].name == "epsilon-edge-remote" &&
      cloudflare_zero_trust_tunnel_cloudflared.edge["epsilon"].config_src == "cloudflare" &&
      length(cloudflare_zero_trust_tunnel_cloudflared_config.edge["epsilon"].config.ingress) == length(local.tunnel_ingress)
    )
    error_message = "Stage 3 must create a separate remote tunnel with the complete ingress list."
  }
}

run "reject_tunnel_without_access" {
  command = plan

  variables {
    enable_remote_tunnel = true
  }

  expect_failures = [
    cloudflare_zero_trust_tunnel_cloudflared_config.edge,
  ]
}

run "tasks_verified_callbacks" {
  command = plan
  variables {
    enable_service_access = true
    tasks_mcp_redirect_uris = [
      "https://chatgpt.com/connector/oauth/fixture",
      "https://oauth-redirect.googleusercontent.com/r/fixture",
    ]
  }
  assert {
    condition = (
      cloudflare_zero_trust_access_application.tasks_mcp[0].oauth_configuration.dynamic_client_registration.enabled &&
      !cloudflare_zero_trust_access_application.tasks_mcp[0].oauth_configuration.dynamic_client_registration.allow_any_on_localhost &&
      !cloudflare_zero_trust_access_application.tasks_mcp[0].oauth_configuration.dynamic_client_registration.allow_any_on_loopback &&
      toset(cloudflare_zero_trust_access_application.tasks_mcp[0].oauth_configuration.dynamic_client_registration.allowed_uris) == toset(var.tasks_mcp_redirect_uris) &&
      !cloudflare_zero_trust_access_application.service["mcp"].oauth_configuration.dynamic_client_registration.enabled
    )
    error_message = "Allow only exact client callbacks for Tasks."
  }
}

run "reject_wildcard_callback" {
  command = plan
  variables {
    tasks_mcp_redirect_uris = ["https://chatgpt.com/connector/oauth/*"]
  }
  expect_failures = [var.tasks_mcp_redirect_uris]
}
