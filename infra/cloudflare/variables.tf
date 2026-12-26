variable "cf_account_id" {
  type        = string
  description = "Cloudflare account ID for the Zero Trust organization."
}

variable "cf_team_name" {
  type        = string
  description = "Team name before .cloudflareaccess.com."
}

variable "admin_email" {
  type        = string
  default     = "ubritos@gmail.com"
  description = "Authorized administrator email address for the Fleet admin Access policy."
}

variable "google_idp_id" {
  type        = string
  description = "UUID of the existing Cloudflare-side Google identity provider (managed outside IaC so the Google OAuth client secret never enters state)."

  validation {
    condition     = can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", var.google_idp_id))
    error_message = "google_idp_id must be a lowercase UUID."
  }
}

variable "state_encryption_passphrase" {
  type        = string
  sensitive   = true
  description = "Passphrase for OpenTofu native AES-GCM state and plan encryption (min 16 characters; inject from SOPS/operator env, never commit)."

  validation {
    condition     = length(var.state_encryption_passphrase) >= 16
    error_message = "state_encryption_passphrase must be at least 16 characters."
  }
}

variable "enable_service_access" {
  type        = bool
  default     = false
  description = "Enforce Cloudflare Access on the production service hostnames."
}

variable "mfa_services" {
  type        = set(string)
  default     = []
  description = "Optional service keys that selectively require Cloudflare Access TOTP/security-key MFA (4h session). Empty by default so all protected apps use the owner email allowlist without org-wide MFA."

  validation {
    condition     = length(setsubtract(var.mfa_services, keys(local.protected_services))) == 0
    error_message = "Every entry in mfa_services must match a protected service key in services (e.g. wealthfolio, market-desk), not a subdomain."
  }
}

variable "enable_remote_tunnel" {
  type        = bool
  default     = false
  description = "Create epsilon-edge-remote alongside the existing locally managed tunnel."
}

variable "services" {
  type = map(object({
    hostname     = string
    auth         = string
    bypass_paths = list(string)
  }))

  validation {
    condition = alltrue([
      for service in values(var.services) : contains(["bypass", "one_factor", "two_factor"], service.auth)
    ])
    error_message = "Every service must use bypass, one_factor, or two_factor."
  }

  validation {
    condition = alltrue(flatten([
      for service in values(var.services) : [
        for path in service.bypass_paths :
        can(regex("^(/[A-Za-z0-9._-]+)+(/\\*?)?$", path)) && !can(regex("(^|/)\\.\\.(/|$)", path))
      ]
    ]))
    error_message = "Bypass paths must be literal paths (without ..) with an optional trailing / or /*."
  }
}

variable "tasks_mcp_redirect_uris" {
  type        = set(string)
  default     = []
  description = "Exact verified client callbacks. Leave empty to disable registration."
  validation {
    condition = alltrue([
      for uri in var.tasks_mcp_redirect_uris :
      can(regex("^https://(chatgpt[.]com/connector/oauth/|oauth-redirect[.]googleusercontent[.]com/[ar]/)[A-Za-z0-9_-]+$", uri)) ||
      uri == "https://chatgpt.com/connector_platform_oauth_redirect"
    ])
    error_message = "Use an exact production ChatGPT or Gemini callback without wildcards, queries or fragments."
  }
}
