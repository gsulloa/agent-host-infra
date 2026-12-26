variable "region" {
  description = "AWS region."
  type        = string
}

variable "name" {
  description = "Base name for host resources."
  type        = string
}

variable "arch" {
  description = "Host CPU architecture. x86_64 maps to an amd64 AMI."
  type        = string
  default     = "arm64"

  validation {
    condition     = contains(["arm64", "x86_64"], var.arch)
    error_message = "arch must be one of: arm64, x86_64."
  }
}

variable "instance_type" {
  description = "EC2 instance type."
  type        = string
  default     = "m7g.large"
}

variable "root_volume_gb" {
  description = "Root EBS volume size in GiB: launch size, and with volume parking the size the Step Function restores (SSM)."
  type        = number
  default     = 30

  validation {
    condition     = var.root_volume_gb >= 8 && var.root_volume_gb <= 16384 && floor(var.root_volume_gb) == var.root_volume_gb
    error_message = "root_volume_gb must be a whole number between 8 and 16384 GiB."
  }
}

variable "data_volume_gb" {
  description = "Persistent data EBS volume size in GiB. EBS cannot shrink in place: lowering it on a deployed host needs a new volume and a data copy (docs/operations.md). With enable_volume_parking it is the size the Step Function restores (SSM /agent-host/config/data_volume_gb)."
  type        = number
  default     = 30

  validation {
    condition     = var.data_volume_gb >= 20 && var.data_volume_gb <= 16384 && floor(var.data_volume_gb) == var.data_volume_gb
    error_message = "data_volume_gb must be a whole number between 20 and 16384 GiB."
  }
}

variable "idle_minutes" {
  description = "Minutes without activity before shutdown."
  type        = number
  default     = 30
}

variable "boot_grace_minutes" {
  description = "Minutes after boot that never trigger an idle shutdown."
  type        = number
  default     = 15
}

variable "warn_minutes" {
  description = "Minutes before shutdown to send the warning."
  type        = number
  default     = 5
}

variable "max_uptime_hours" {
  description = "Maximum uptime in hours; 0 disables the hard uptime limit."
  type        = number
  default     = 12
}

variable "node_version" {
  description = "Node.js version installed on the host."
  type        = string
  default     = "22.16.0"
}

variable "agent_clis" {
  description = "Agent CLIs installed on the host."
  type        = list(string)
  default     = ["claude-code", "codex", "gh", "openspec"]
}

variable "agents_pipeline_repo" {
  description = "Optional GitHub OWNER/REPO of the agents pipeline preinstalled for the agent user. Empty disables it. Keep it out of the repo (gitignored local.auto.tfvars or TF_VAR_agents_pipeline_repo)."
  type        = string
  default     = ""

  validation {
    condition = var.agents_pipeline_repo == "" || (
      can(regex("^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9_][A-Za-z0-9_.-]{0,99}$", var.agents_pipeline_repo)) &&
      !strcontains(var.agents_pipeline_repo, "..")
    )
    error_message = "agents_pipeline_repo must be empty or a GitHub OWNER/REPO."
  }
}

variable "ssh_public_key" {
  description = "Optional SSH public key. Empty means SSM Session Manager only."
  type        = string
  default     = ""
}

variable "enable_remote_start" {
  description = "Create the remote-start token parameter."
  type        = bool
  default     = true
}

variable "enable_cloudwatch_logs" {
  description = "Create the CloudWatch log group and allow the instance role to write to it."
  type        = bool
  default     = false
}

variable "enable_cpu_idle_safety" {
  description = "Enable the low-CPU safety alarm (off by default)."
  type        = bool
  default     = false
}

variable "alert_email" {
  description = "Optional email subscribed to the alerts SNS topic and budgets."
  type        = string
  default     = null
  nullable    = true
}

variable "monthly_budget_usd" {
  description = "Monthly AWS budget limit in USD."
  type        = number
  default     = 20
}

variable "instance_hourly_usd" {
  description = "Reference hourly price for status output."
  type        = number
  default     = 0.082
}

variable "tags" {
  description = "Tags applied to every host resource."
  type        = map(string)
  default     = {}
}

variable "runtime" {
  description = "Active runtime name."
  type        = string
}

variable "runtime_version" {
  description = "Active runtime version."
  type        = string
}

variable "runtime_manifest" {
  description = "Parsed runtime manifest.env map."
  type        = map(string)
}

variable "kms_key_arn" {
  description = "Shared agent-host CMK ARN."
  type        = string
}

variable "artifacts_bucket" {
  description = "S3 bucket that stores host bundles."
  type        = string
}

variable "subnet_id" {
  description = "Subnet where the host is launched."
  type        = string
}

variable "availability_zone" {
  description = "Availability zone for the data volume."
  type        = string
}

variable "security_group_id" {
  description = "Egress-only security group id."
  type        = string
}

variable "enable_volume_parking" {
  description = "Volume parking (#58). false: Terraform manages the data volume (data_live). true: Terraform creates no data volume and publishes the cycle sizes in SSM for modules/parking. Turning it on for a deployment that still manages data_live fails on prevent_destroy until Terraform forgets that volume (docs/volume-parking-activation.md)."
  type        = bool
  default     = false
}
