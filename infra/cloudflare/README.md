# Cloudflare Access and epsilon-edge

Run this root from `infra/cloudflare/`. It uses local state independent of the OCI and router roots, encrypted at rest with OpenTofu native AES-GCM (`enforced = true` for both state and saved plans in `versions.tf`). Keep credentials and the encryption passphrase in sops and inject them into the environment when running OpenTofu.

## Credentials, state encryption, and existing resources

Scope `CLOUDFLARE_API_TOKEN` to the Cloudflare account. Grant account-level **Access: Apps and Policies Edit** and **Access: Organizations, Identity Providers, and Groups Edit**. For tunnel adoption, add account-level **Cloudflare Tunnel Edit**. This root uses existing DNS records.

Manage the **Google OAuth IdP** directly in the Cloudflare Zero Trust dashboard (redirect URI `https://<team>.cloudflareaccess.com/cdn-cgi/access/callback`) so the Google OAuth client secret never enters OpenTofu variables, plans, or state. All protected applications and Home Assistant pin `allowed_idps` strictly to that Google IdP UUID (no Cloudflare Account IdP and no One-Time PIN). Keep an encrypted recovery copy of the Google OAuth JSON in operator-only SOPS, not in plaintext files or Git.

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
tofu -chdir=infra/cloudflare state list
```

## Staged cutover and rollback checklist

Keep Authelia and the local `epsilon-edge` tunnel active until every verification step below passes.

0. **Pre-cutover read-only check (no mutations):**
   - Run the IdP lookup above plus a read-only listing of existing Access applications and tunnels to confirm zero overlap with the planned resource names.
   - Run `tofu plan` with `enable_service_access = false` and `remote_tunnel_id = null` and review the exact diff before applying anything.
1. **Stage 1 — Policies and Home Assistant OIDC (`enable_service_access = false`, `remote_tunnel_id = null`):**
   - Apply the reusable policies (`Fleet admin` allow `ubritos@gmail.com`; `Public path bypass`) and `homeassistant` OIDC SaaS app. The SaaS app issues OIDC tokens while leaving Home Assistant's HTTP routes and Authelia untouched.
   - Store the generated HA OIDC client credentials in sops. Use Authorization Code with PKCE (`code_challenge_method=S256`) and keep Google as the sole IdP so `iss`/`sub` stay stable.
   - Update `/home/repparw/services/hass/configuration.yaml` (`auth_oidc`: `discovery_url`, `client_id`, `client_secret`) and adjust `roles` (`admin: admins` / `user: not_allowed` currently depends on Authelia's `groups` claim, which personal Google OAuth via Cloudflare Access does not emit). Verify OIDC login and callback before retiring Authelia.
   - **Rollback:** Point `auth_oidc` back to `https://auth.repparw.com/.well-known/openid-configuration`; no live service ingress was altered.
2. **Stage 2 — Self-hosted Access apps alongside Authelia (`enable_service_access = true`, `remote_tunnel_id = null`):**
   - By default, all 5 protected services (`paperless`, `miniflux`, `prowlarr`, `wealthfolio`, `market-desk`) use one-factor Google owner allowlist (`24h` session). To require TOTP/security-key MFA selectively on specific apps (without org-wide enforcement), set `mfa_services = ["..."]` using those registry keys (`4h` session + `totp`/`security_key`).
   - Apply `enable_service_access = true`. The 7 verified path-bypass apps (`paper`: `/accounts/login/`, `/api/*`, `/share/*`; `portfolio`: `/api/v1/auth/status`; `prowlarr`: `/ping`; `rss`: `/healthcheck`, `/v1/*`) are created before the 5 hostname-wide apps.
   - Verify authorized Google browser logins, denied unauthenticated requests on all 5 protected hostnames, active API clients (`paper.repparw.com/api/*`, `rss.repparw.com/v1/*`), Paperless share links (`paper.repparw.com/share/*`), and unauthenticated healthchecks (`/accounts/login/`, `/api/v1/auth/status`, `/ping`, `/healthcheck`). Expect the existing Authelia prompt at the origin during this overlap stage.
   - Reconcile Paperless remote-user auth before removing Authelia forward-auth: Paperless currently reads `HTTP_REMOTE_USER` (`repparw`) while Cloudflare Access sends `Cf-Access-Authenticated-User-Email` (`ubritos@gmail.com`). Because `/api/*`, `/share/*`, and `/accounts/login/` bypass Access and tunnel JWT validation, strip client-supplied `Cf-Access-Authenticated-User-Email` in Traefik on bypassed routes (or validate `Cf-Access-Jwt-Assertion`) and verify a spoofed `Cf-Access-Authenticated-User-Email` header on `/api/*` is rejected before retiring Authelia.
   - **Rollback:** Set `enable_service_access = false` and run `tofu apply`; Authelia and the local tunnel connector continue serving traffic unchanged.
3. **Stage 3 — Remote tunnel adoption (`TF_VAR_remote_tunnel_id=<uuid>`):**
   - Save the current local ingress and confirm the existing `epsilon-edge` UUID in the Cloudflare dashboard. Convert `epsilon-edge` to remote management and verify connector health.
   - Set `TF_VAR_remote_tunnel_id` to that UUID so OpenTofu imports the tunnel and its configuration at plan time (or import explicitly):

   ```sh
   tofu import 'cloudflare_zero_trust_tunnel_cloudflared.edge["epsilon"]' \
     "$TF_VAR_cf_account_id/$TF_VAR_remote_tunnel_id"
   tofu import 'cloudflare_zero_trust_tunnel_cloudflared_config.edge["epsilon"]' \
     "$TF_VAR_cf_account_id/$TF_VAR_remote_tunnel_id"
   ```

   - Review the plan for imports and ingress changes. Enable URL normalization in Cloudflare (incoming + origin) and pass `--disable-path-normalization=false` to the remote `cloudflared` connector on `epsilon` so edge, connector, and origin agree on path boundaries. Verify bypass paths, protected routes, and unknown-host / `jellyfin.repparw.com` 404 fallback before stopping Authelia. [Cloudflare tunnel path matching](https://developers.cloudflare.com/tunnel/features/locally-managed-tunnels/configuration-file/)
   - **Rollback:** Keep the local `cloudflared` config available in NixOS during transition. If remote routing regresses, revert to local ingress, remove both tunnel resources from OpenTofu state first so `prevent_destroy = true` does not block (and the live tunnel is never deleted), and then unset `remote_tunnel_id`:

   ```sh
   tofu state rm 'cloudflare_zero_trust_tunnel_cloudflared_config.edge["epsilon"]'
   tofu state rm 'cloudflare_zero_trust_tunnel_cloudflared.edge["epsilon"]'
   ```

4. **Stage 4 — Authelia stop & Phase 2 cleanup PR:**
   - Only after Stages 1–3, Paperless remote-user mapping, and Home Assistant OIDC are verified live: stop `container@authelia.service` on `epsilon` as a reversible soak test, then prepare the Phase 2 cleanup PR to remove Authelia declarations.

## Regenerate the service inputs

Run from the repository root after changing the service registry.

```sh
nix eval --json .#cloudflareIngress | jq -S . > infra/cloudflare/services.auto.tfvars.json
```

The `cloudflare-ingress-drift` flake check compares the committed file with the evaluated export.
