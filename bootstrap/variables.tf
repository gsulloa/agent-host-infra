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

variable "state_noncurrent_version_days" {
  description = "Days S3 keeps a replaced (noncurrent) version of the Terraform state before deleting it. Trade-off: recovery window after a bad apply versus how long old states, which may hold revoked secrets written before #18, survive."
  type        = number
  default     = 30

  validation {
    condition     = var.state_noncurrent_version_days >= 7 && var.state_noncurrent_version_days <= 90 && floor(var.state_noncurrent_version_days) == var.state_noncurrent_version_days
    error_message = "state_noncurrent_version_days must be a whole number between 7 and 90."
  }
}
