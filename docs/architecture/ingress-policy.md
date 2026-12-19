---
type: Architecture Concept
title: Ingress policy decisions
description: Reasons for centralized routing and authorization.
when: Read when reviewing authentication bypasses, public exposure, or ingress design.
resource: modules/_services/ingress-policy.nix
tags: [architecture, services, proxy, authentication]
---

# Ingress policy decisions

[The ingress policy](../../modules/_services/ingress-policy.nix) generates
Traefik routes and the service inputs for [Cloudflare Access](../../infra/cloudflare/).
Keep these in sync so that a protected route cannot reach the backend through
an unprotected entry point. Cloudflare Access checks the user's identity, and `cloudflared` cryptographically
verifies `Cf-Access-Jwt-Assertion` against each protected application's audience
before forwarding to Traefik's loopback `tunnel` entrypoint (`127.0.0.1:8443`).
An `nftables` `output` rule restricts `127.0.0.1:8443` to the dedicated
`cloudflared` system user (`meta skuid`) and restricts host-originated
connections to identity-trusting container listeners (`miniflux`, `paperless`)
to the `traefik` service user, so unrelated local processes cannot reach
protected routers or those backends directly with forged headers. Traefik
enforces the expected Access headers, maps the owner email to `Remote-User` for
Miniflux, strips `Remote-User` on other protected routes, and strips all
identity headers on bypass and healthcheck routes.

Authentication exceptions and health-check bypasses are security decisions.
Before you broaden one, review its intended consumers and its explicit route and
path restrictions. Keep any such exception in the shared policy, and do not add
one-off proxy routes in a service module.

Public ingress normally uses Cloudflare Tunnel, with separate direct paths only
where their purpose requires them. Local access, DNS, certificate handling, and
the Access allowlist are managed across Nix and OpenTofu. Do not maintain a second list of
public endpoints or firewall ports in this document.
