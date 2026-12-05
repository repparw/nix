variable "cf_account_id" {
  type        = string
  description = "Cloudflare account ID for the Zero Trust organization."
}

variable "cf_team_name" {
  type        = string
  description = "Team name before .cloudflareaccess.com."
}

variable "google_client_id" {
  type = string
}

variable "google_client_secret" {
  type      = string
  sensitive = true
}

variable "enable_service_access" {
  type        = bool
  default     = false
  description = "Enforce Cloudflare Access on the production service hostnames."
}

variable "remote_tunnel_id" {
  type        = string
  default     = null
  description = "Existing epsilon-edge UUID, set after converting the tunnel to remote management."
}

variable "services" {
  type = map(object({
    hostname     = string
    auth         = string
    healthcheck  = string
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
        for path in service.bypass_paths : can(regex("^(/[A-Za-z0-9_-]+)+(/\\*)?$", path))
      ]
    ]))
    error_message = "Bypass paths must be literal paths with an optional trailing /*."
  }
}
