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

## Production changes and recovery

Set both flags before planning against production. They default to false for an empty account. Disabling Access on a running installation would remove the login gate.

```sh
export TF_VAR_enable_service_access=true
export TF_VAR_enable_remote_tunnel=true
tofu plan -out=change.tfplan
```

Review the plan before applying it. The proxied apex targets `epsilon-edge-remote` and the wildcard follows the apex. Keep Jellyfin outside the tunnel. Restore a known good ingress configuration through this root if a route breaks. The former local tunnel has been deleted. Its UUID cannot serve as a DNS rollback target.

The connector and Traefik's local `cf-access-auth` ForwardAuth verifier both validate the Cloudflare Access JWT signature, issuer, expiry, and per-application audience before forwarding a protected request. Export the per-service AUD map from OpenTofu into SOPS/NixOS (`modules.edge-tunnel.access.audiencesFile` or `modules.edge-tunnel.access.audiences`) after creating or rotating Access applications:

```sh
tofu output -json service_access_audiences
```

Keep the listener on loopback. `cf-access-auth` strips client-supplied identity headers and maps the verified owner Access email claim to Miniflux's `Remote-User` account; Miniflux trusts only the host side of its container link. Keep API and health routes separate and strip identity headers on them. Disabling local authentication globally in Miniflux also disables Basic Auth for API clients.

To roll back Miniflux proxy login, restore an Epsilon generation that still uses the remote tunnel and predates proxy login. Verify the RSS web page still requires Access, the health check returns 200 and an anonymous request to `/v1/me` returns 401.

## Regenerate the service inputs

Run from the repository root after changing the service registry.

```sh
nix eval --json .#cloudflareIngress | jq -S . > infra/cloudflare/services.auto.tfvars.json
```

The `cloudflare-ingress-drift` flake check compares the committed file with the evaluated export.
