# Cloudflare Access and epsilon-edge

Use the [authoritative checkout](../AGENTS.md) on Alpha. Keep credentials and
the encryption passphrase in SOPS.

## Credentials and login methods

Scope `CLOUDFLARE_API_TOKEN` to the Cloudflare account. Grant **Access: Apps
and Policies Edit** and **Access: Organizations, Identity Providers, and
Groups Edit**. For the remote tunnel, add **Cloudflare Tunnel Edit**.
Managing the Paperless Mobile token also requires **Access: Service Tokens Edit**.

Manage the Google OAuth identity provider in the Zero Trust dashboard so the
client secret stays out of plans and state. Use
`https://<team>.cloudflareaccess.com/cdn-cgi/access/callback` as the redirect
URI and keep an encrypted recovery copy of the OAuth JSON in operator-only
SOPS. Home Assistant pins Google to keep the OIDC subject stable. Review new
organization login methods for every application that inherits them.

Set `TF_VAR_cf_account_id` and `TF_VAR_cf_team_name` (the part before
`.cloudflareaccess.com`). Set `TF_VAR_google_idp_id` to the existing Google
provider's UUID from Cloudflare. Inject `TF_VAR_state_encryption_passphrase`
from SOPS before initialization.

```sh
tofu init
curl -fsS -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
  "https://api.cloudflare.com/client/v4/accounts/$TF_VAR_cf_account_id/access/identity_providers" |
  jq '.result[] | select(.type == "google") | {id, name, type}'
```

### Encrypted state recovery

Home Assistant's OIDC client secret can appear in state. Keep
[encryption](versions.tf) enforced for both state and plans. Follow
[Alpha's recovery procedure](../../docs/runbooks/host-recovery.md#restore-the-opentofu-state).
From an isolated copy of this root with the restored state and the original
`TF_VAR_state_encryption_passphrase`, verify `tofu state list`. If decryption
fails, recover the correct passphrase before proceeding.

## Production changes and recovery

Set both flags before planning against production. The defaults for an empty
account would remove the login gate from a running installation.

```sh
export TF_VAR_enable_service_access=true
export TF_VAR_enable_remote_tunnel=true
tofu plan -out=change.tfplan
```

Reject plans that bypass the [ingress policy](../../docs/architecture/ingress-policy.md)
or bring Jellyfin into the public tunnel. Recover routes using a known good
configuration. The deleted local tunnel UUID cannot serve as a DNS rollback.

Keep identity headers off Miniflux API and health routes. Disabling local
authentication globally would break Basic Auth for API clients.

To roll back Miniflux proxy login, restore an Epsilon generation that still uses the remote tunnel and predates proxy login. Verify the RSS web page still requires Access, the health check returns 200 and an anonymous request to `/v1/me` returns 401.

## Regenerate the service inputs

After changing the service registry, regenerate the inputs from the repository
root and review the diff before committing.

```sh
nix eval --json .#cloudflareIngress | jq -S . > infra/cloudflare/services.auto.tfvars.json
```

The `cloudflare-ingress-drift` flake check compares the committed file with the evaluated export.
