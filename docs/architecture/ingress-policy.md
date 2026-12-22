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
an unprotected entry point. Cloudflare Access checks the user's identity.
The tunnel connector validates the token for the specific application before
forwarding it to Traefik's loopback listener. A header alone cannot prove identity.

Authentication exceptions and health-check bypasses are security decisions.
Before you broaden one, review its intended consumers and its explicit route and
path restrictions. Keep any such exception in the shared policy, and do not add
one-off proxy routes in a service module.

Public ingress normally uses Cloudflare Tunnel, with separate direct paths only
where their purpose requires them. Local access, DNS, certificate handling, and
the Access allowlist are managed across Nix and OpenTofu. Do not maintain a second list of
public endpoints or firewall ports in this document.
