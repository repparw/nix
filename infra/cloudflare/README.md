# Cloudflare Access and epsilon-edge

Run this root from `infra/cloudflare/`. It uses local state independent of the OCI and router roots. Restrict access to state, backups, and saved plans because they can contain OAuth secrets. Keep credentials in sops and inject them into the environment when running OpenTofu.

## Credentials and existing resources

Scope `CLOUDFLARE_API_TOKEN` to the Cloudflare account. Grant account-level **Access: Apps and Policies Edit** and **Access: Organizations, Identity Providers, and Groups Edit**. For tunnel adoption, add account-level **Cloudflare Tunnel Edit**. This root uses existing DNS records.

Set `TF_VAR_cf_account_id`, `TF_VAR_cf_team_name` (the team name before `.cloudflareaccess.com`), `TF_VAR_google_client_id`, and `TF_VAR_google_client_secret`. Register the Google OAuth redirect URI `https://<team>.cloudflareaccess.com/cdn-cgi/access/callback`.

Initialize the root and look up existing IdP IDs before creating anything. Import either IdP that already exists in this account. Match the configured name and credentials to that IdP or review the intended changes in the plan.

```sh
tofu init
curl -fsS -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
  "https://api.cloudflare.com/client/v4/accounts/$TF_VAR_cf_account_id/access/identity_providers" |
  jq '.result[] | select(.type == "google" or .type == "cloudflare") | {id, name, type}'
tofu import cloudflare_zero_trust_access_identity_provider.google \
  "accounts/$TF_VAR_cf_account_id/$GOOGLE_IDP_ID"
tofu import cloudflare_zero_trust_access_identity_provider.cloudflare_account \
  "accounts/$TF_VAR_cf_account_id/$CLOUDFLARE_IDP_ID"
```

## Staged cutover

1. Start with `enable_service_access = false` and `remote_tunnel_id = null`. Review `tofu plan` and apply the IdPs, reusable policies, and Home Assistant SaaS app. The SaaS app issues OIDC tokens and leaves Home Assistant's HTTP routes available. Retrieve the generated client credentials from the initial state and store them in sops. Use the Authorization Code with PKCE flow and configure the Home Assistant client to send `code_challenge_method=S256`. Keep Google as its sole IdP to preserve the issuer and subject used for account linking. Verify the callback and repeat login before relying on OIDC.
2. Prepare Access MFA enrollment for the two-factor apps before enabling the service apps. Set `enable_service_access = true`, review the plan, and apply. The path bypass apps are created before the hostname-wide policies. Verify authorized and denied browser logins, MFA on the two-factor apps, and unauthenticated requests to each bypass path. Expect the existing Authelia prompt at the origin on protected routes during this stage. If this stage breaks a client, set `enable_service_access = false` and apply while the connector still uses local ingress.
3. Coordinate the tunnel adoption with the connector follow-up. Save the current ingress and confirm the existing tunnel UUID in the Cloudflare dashboard. Convert `epsilon-edge` to remote management through the dashboard and confirm its published routes and connector health. Set `TF_VAR_remote_tunnel_id` to that UUID for OpenTofu to import the tunnel and its configuration at plan time. The equivalent explicit state imports are:

   ```sh
   tofu import 'cloudflare_zero_trust_tunnel_cloudflared.edge["epsilon"]' \
     "$TF_VAR_cf_account_id/$TF_VAR_remote_tunnel_id"
   tofu import 'cloudflare_zero_trust_tunnel_cloudflared_config.edge["epsilon"]' \
     "$TF_VAR_cf_account_id/$TF_VAR_remote_tunnel_id"
   ```

   Review the plan for imports and ingress changes on the existing tunnel. Keep the local connector configuration available during the transition. Enable URL normalization in Cloudflare for both incoming and origin URLs and enable path normalization in the remote connector. The JWT checks depend on the edge, connector, and origin agreeing on path boundaries. Verify the bypass paths, protected routes, and unknown-host fallback against the remote connector before removing Authelia. [Cloudflare tunnel path matching](https://developers.cloudflare.com/tunnel/features/locally-managed-tunnels/configuration-file/)

## Regenerate the service inputs

Run from the repository root after changing the service registry.

```sh
nix eval --json .#cloudflareIngress | jq -S . > infra/cloudflare/services.auto.tfvars.json
```

The `cloudflare-ingress-drift` flake check compares the committed file with the evaluated export.
