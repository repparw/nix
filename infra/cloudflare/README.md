# Cloudflare Access and epsilon-edge

Run this root from `infra/cloudflare/`. It uses local state independent of the OCI and router roots, encrypted at rest with OpenTofu native AES-GCM (`enforced = true` for both state and saved plans in `versions.tf`). Keep credentials and the encryption passphrase in sops and inject them into the environment when running OpenTofu.

## Credentials, state encryption, and existing resources

Scope `CLOUDFLARE_API_TOKEN` to the Cloudflare account. Grant account-level **Access: Apps and Policies Edit** and **Access: Organizations, Identity Providers, and Groups Edit**. For the separate remote tunnel, add account-level **Cloudflare Tunnel Edit**. This root uses existing DNS records.

Manage the **Google OAuth IdP** directly in the Cloudflare Zero Trust dashboard (redirect URI `https://<team>.cloudflareaccess.com/cdn-cgi/access/callback`) so the Google OAuth client secret never enters OpenTofu variables, plans, or state. Home Assistant pins Google to keep the OIDC subject stable. Self-hosted apps inherit the organization login methods. Review every new login method before enabling it because it becomes available on all five apps. Keep an encrypted recovery copy of the Google OAuth JSON in operator-only SOPS, not in plaintext files or Git.

Set `TF_VAR_cf_account_id`, `TF_VAR_cf_team_name` (the team name before `.cloudflareaccess.com`), `TF_VAR_google_idp_id` (UUID of the Cloudflare-side Google IdP), and `TF_VAR_state_encryption_passphrase` (16+ characters, injected from SOPS; OpenTofu fails closed if missing or wrong).

Look up the existing Google IdP UUID before planning or applying:

```sh
tofu init
curl -fsS -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
  "https://api.cloudflare.com/client/v4/accounts/$TF_VAR_cf_account_id/access/identity_providers" |
  jq '.result[] | select(.type == "google") | {id, name, type}'
```

### Encrypted state recovery

Both `terraform.tfstate` and saved `*.tfplan` files are encrypted via PBKDF2 + AES-GCM (`enforced = true`). Running `tofu` without `TF_VAR_state_encryption_passphrase` or with the wrong passphrase fails closed. After any apply or import, back up the encrypted state file via Alpha's encrypted restic backup and verify recovery with:

```sh
tofu state list
```

## Staged cutover and rollback checklist

Keep Authelia and the local `epsilon-edge` tunnel active until every verification step below passes.

0. **Pre-cutover read-only check (no mutations):**
   - Run the IdP lookup above plus a read-only listing of existing Access applications and tunnels to confirm zero overlap with the planned resource names.
   - Run `tofu plan` with `enable_service_access = false` and `enable_remote_tunnel = false` and review the exact diff before applying anything.
1. **Stage 1 — Policies and Home Assistant OIDC (`enable_service_access = false`, `enable_remote_tunnel = false`):**
   - Apply the reusable policies (`Fleet admin` allow `ubritos@gmail.com`; `Public path bypass`) and `homeassistant` OIDC SaaS app. The SaaS app issues OIDC tokens while leaving Home Assistant's HTTP routes and Authelia untouched.
   - Store the generated HA OIDC client credentials in sops. Use Authorization Code with PKCE (`code_challenge_method=S256`) and keep Google as the sole IdP so `iss`/`sub` stay stable.
   - Update `/home/repparw/services/hass/configuration.yaml` (`auth_oidc`: `discovery_url`, `client_id`, `client_secret`) and adjust `roles` (`admin: admins` / `user: not_allowed` currently depends on Authelia's `groups` claim, which personal Google OAuth via Cloudflare Access does not emit). Verify OIDC login and callback before retiring Authelia.
   - **Rollback:** Point `auth_oidc` back to `https://auth.repparw.com/.well-known/openid-configuration`; no live service ingress was altered.
2. **Stage 2 — Self-hosted Access apps alongside Authelia (`enable_service_access = true`, `enable_remote_tunnel = false`):**
   - By default, all 5 protected services (`paperless`, `miniflux`, `prowlarr`, `wealthfolio`, `market-desk`) use owner email allowlist (`24h` session). To require TOTP/security-key MFA selectively on specific apps (without org-wide enforcement), set `mfa_services = ["..."]` using those registry keys (`4h` session + `totp`/`security_key`).
   - Apply `enable_service_access = true`. The 7 verified path-bypass apps (`paper`: `/accounts/login/`, `/api/*`, `/share/*`; `portfolio`: `/api/v1/auth/status`; `prowlarr`: `/ping`; `rss`: `/healthcheck`, `/v1/*`) are created before the 5 hostname-wide apps.
   - Verify authorized Google browser logins, denied unauthenticated requests on all 5 protected hostnames, active API clients (`paper.repparw.com/api/*`, `rss.repparw.com/v1/*`), Paperless share links (`paper.repparw.com/share/*`), and unauthenticated healthchecks (`/accounts/login/`, `/api/v1/auth/status`, `/ping`, `/healthcheck`). Expect the existing Authelia prompt at the origin during this overlap stage.
   - Confirm Paperless maps the Access email to the existing administrator and retains document ownership. Check that bypass routes strip identity headers and protected routers only listen on the tunnel entry point.
   - Before Stage 3, roll back by disabling service Access only if Authelia still protects every route. Review the saved plan before applying.
3. **Parallel tunnel cutover**
   - Keep both `TF_VAR_enable_service_access=true` and `TF_VAR_enable_remote_tunnel=true` set for every subsequent plan. The first tunnel plan should create only `epsilon-edge-remote` and its ingress configuration. Never import or replace the local tunnel. Save its UUID and the original proxied apex and wildcard records.
   - Encrypt the new connector token with SOPS for Epsilon. Deploy the [connector](../../modules/aspects/edge-tunnel.nix) alongside the original. Check both services and verify that the remote configuration matches the intended hostnames, path order, Access audiences and final 404. Check the normalization settings at the edge and origin before relying on path exclusions.
   - Add a temporary proxied CNAME for `prowlarr` to the new UUID under `cfargotunnel.com`. Verify a signed-out redirect, a successful Google login through to the origin, and a successful `/ping`. Confirm the new connector's request counters increase. Remove this override to test rollback through the wildcard.
   - Once the persistent connector is healthy, change only the proxied apex tunnel target. Preserve the wildcard and all unrelated records. Repeat the Stage 2 checks and verify Home Assistant, the apex, monitoring, and private-only Jellyfin.
   - **Rollback** by restoring the old proxied apex target and removing any temporary Prowlarr override. Keep both connectors running through DNS propagation. Confirm requests reach the original connector. Leave the remote resources in state and both flags enabled.
4. **Retire Authelia**
   - Verify Home Assistant browser and native login, existing roles, logout and fallback access. Check Paperless identity and clients and all remaining Authelia dependencies. Remove forward-auth only after proving the replacement checks, with the previous generation available for rollback. Repeat the protected and bypass checks before stopping Authelia for a soak. Restart Authelia and restore the previous routing and middleware if a check fails.

## Regenerate the service inputs

Run from the repository root after changing the service registry.

```sh
nix eval --json .#cloudflareIngress | jq -S . > infra/cloudflare/services.auto.tfvars.json
```

The `cloudflare-ingress-drift` flake check compares the committed file with the evaluated export.
