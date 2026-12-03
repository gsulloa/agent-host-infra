variable "region" {
  description = "AWS region for the bootstrap resources."
  type        = string
  default     = "us-east-1"
}

variable "name" {
  description = "Base name used for buckets, keys and roles."
  type        = string
  default     = "agent-host"
}

variable "github_repo" {
  description = "GitHub repository allowed to assume the OIDC roles, as owner/repo."
  type        = string
  default     = "gsulloa/agent-host-infra"
}

variable "enable_github_oidc" {
  description = "Create the GitHub OIDC roles. CI is not enabled in this issue; roles are prepared for a future activation."
  type        = bool
  default     = true
}

variable "create_github_oidc_provider" {
  description = "Create the account-level GitHub OIDC provider. Set false and import when it already exists."
  type        = bool
  default     = true
}

variable "tags" {
  description = "Tags applied to every bootstrap resource."
  type        = map(string)
  default = {
    Project   = "agent-host"
    ManagedBy = "terraform"
  }
}
