variable "region" {
  description = "AWS region for the host environment."
  type        = string
  default     = "us-east-1"
}

variable "name" {
  description = "Base name for resources in this environment."
  type        = string
  default     = "agent-host"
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
  description = "EC2 instance type for the host."
  type        = string
  default     = "m7g.large"
}

variable "root_volume_gb" {
  description = "Root EBS volume size in GiB."
  type        = number
  default     = 30

  validation {
    condition     = var.root_volume_gb >= 8 && var.root_volume_gb <= 16384 && floor(var.root_volume_gb) == var.root_volume_gb
    error_message = "root_volume_gb must be a whole number between 8 and 16384 GiB."
  }
}

variable "enable_volume_parking" {
  description = "Volume parking (#58). Prod runs it since #64 (terraform.tfvars). Never set it back to false on an activated deployment: the plan fails on purpose (prevent_destroy on the parking table and Recycle Bin rule). A new deployment starts with false; see docs/volume-parking-activation.md."
  type        = bool
  default     = false
}

variable "volume_parking_triggers_enabled" {
  description = "Volume parking kill switch (#63): false disables the stopped and daily reconcile rules (no automatic park, reconcile or snapshot retention). Manual executions still work."
  type        = bool
  default     = true
}

variable "volume_parking_keep_last" {
  description = "Verified cycle snapshots always kept per role (#63)."
  type        = number
  default     = 3

  validation {
    condition     = var.volume_parking_keep_last == floor(var.volume_parking_keep_last) && var.volume_parking_keep_last >= 1 && var.volume_parking_keep_last <= 20
    error_message = "volume_parking_keep_last must be a whole number between 1 and 20."
  }
}

variable "volume_parking_keep_daily_days" {
  description = "Days with one kept verified snapshot per role (#63)."
  type        = number
  default     = 7

  validation {
    condition     = var.volume_parking_keep_daily_days == floor(var.volume_parking_keep_daily_days) && var.volume_parking_keep_daily_days >= 0 && var.volume_parking_keep_daily_days <= 35
    error_message = "volume_parking_keep_daily_days must be a whole number between 0 and 35."
  }
}

variable "volume_parking_retention_dry_run" {
  description = "Plan snapshot retention without deleting (#63)."
  type        = bool
  default     = false
}

variable "data_volume_gb" {
  description = "Persistent data EBS volume size in GiB. EBS cannot shrink in place: lowering it on a deployed host needs a new volume and a data copy (docs/operations.md). With volume parking it is the size every restore creates (prod: 100) and the filesystem grows online."
  type        = number
  default     = 30

  validation {
    condition     = var.data_volume_gb >= 20 && var.data_volume_gb <= 16384 && floor(var.data_volume_gb) == var.data_volume_gb
    error_message = "data_volume_gb must be a whole number between 20 and 16384 GiB."
  }
}

variable "vpc_cidr" {
  description = "CIDR for the dedicated VPC."
  type        = string
  default     = "10.42.0.0/16"
}

variable "subnet_cidr" {
  description = "CIDR for the single public subnet."
  type        = string
  default     = "10.42.1.0/24"
}

variable "idle_minutes" {
  description = "Minutes without activity before shutdown."
  type        = number
  default     = 30

  validation {
    condition     = var.idle_minutes > 0 && var.idle_minutes > var.warn_minutes
    error_message = "idle_minutes must be greater than zero and greater than warn_minutes."
  }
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
  description = "Create the remote-start Lambda, Function URL and token parameter."
  type        = bool
  default     = true
}

variable "enable_control_app" {
  description = "Create the phone control app (Lambda, Function URL, SSM documents and secrets)."
  type        = bool
  default     = false
}

variable "control_app_paused" {
  description = "Kill switch for the control app: reserved concurrency 0 makes it answer 429."
  type        = bool
  default     = false
}

variable "control_app_session_days" {
  description = "Lifetime in days of a control app session cookie (not sliding)."
  type        = number
  default     = 30

  validation {
    condition     = var.control_app_session_days == floor(var.control_app_session_days) && var.control_app_session_days >= 1 && var.control_app_session_days <= 90
    error_message = "control_app_session_days must be an integer between 1 and 90."
  }
}

variable "control_app_max_hold_hours" {
  description = "Longest hold the control app accepts, in hours."
  type        = number
  default     = 12

  validation {
    condition     = var.control_app_max_hold_hours == floor(var.control_app_max_hold_hours) && var.control_app_max_hold_hours >= 1 && var.control_app_max_hold_hours <= 12
    error_message = "control_app_max_hold_hours must be an integer between 1 and 12."
  }
}

variable "control_app_schedule_max_days" {
  description = "Furthest one-shot scheduled start the control app accepts, in days (#62)."
  type        = number
  default     = 7

  validation {
    condition     = var.control_app_schedule_max_days == floor(var.control_app_schedule_max_days) && var.control_app_schedule_max_days >= 1 && var.control_app_schedule_max_days <= 14
    error_message = "control_app_schedule_max_days must be an integer between 1 and 14."
  }
}

variable "volume_init_usd_per_gib" {
  description = "Price per GiB of full snapshot size of the EBS provisioned volume initialization rate, for the fast start estimate (#62). us-east-1: 0.0036 for 201-300 MiB/s (the fast start default, 300), 0.0024 for 100-200 MiB/s (EBS pricing page). Null shows it as not configured."
  type        = number
  default     = null
  nullable    = true

  validation {
    condition     = var.volume_init_usd_per_gib == null || try(var.volume_init_usd_per_gib >= 0, false)
    error_message = "volume_init_usd_per_gib must be null or not negative."
  }
}

variable "enable_tailscale" {
  description = "Documented future option; not implemented in this issue."
  type        = bool
  default     = false
}

variable "enable_cloudwatch_logs" {
  description = "Create the CloudWatch log group and allow the instance role to write to it."
  type        = bool
  default     = false
}

variable "enable_cpu_idle_safety" {
  description = "Enable the low-CPU safety alarm (off by default; can stop LLM-idle agents)."
  type        = bool
  default     = false
}

variable "alert_email" {
  description = "Email for the alerts SNS topic and budget notifications. Pass it with TF_VAR_alert_email or envs/prod/local.auto.tfvars (gitignored); never commit it."
  type        = string
  default     = null
  nullable    = true
}

variable "monthly_budget_usd" {
  description = "Monthly AWS budget limit in USD."
  type        = number
  default     = 20

  validation {
    condition     = var.monthly_budget_usd > 0
    error_message = "monthly_budget_usd must be greater than zero."
  }
}

variable "instance_hourly_usd" {
  description = "Reference hourly price used for cost estimates and status output."
  type        = number
  default     = 0.082
}

variable "tags" {
  description = "Additional tags applied to every resource."
  type        = map(string)
  default     = {}
}

variable "agent_host_runtime" {
  description = "Active runtime adapter under host/runtimes/."
  type        = string
  default     = "paseo"

  validation {
    condition     = fileexists("${path.root}/../../host/runtimes/${var.agent_host_runtime}/manifest.env")
    error_message = "No manifest found for the selected runtime under host/runtimes/<runtime>/manifest.env."
  }
}

variable "agent_host_runtime_version" {
  description = "Runtime version override. Null uses RUNTIME_DEFAULT_VERSION from the manifest."
  type        = string
  default     = null
  nullable    = true

  validation {
    condition = (
      var.agent_host_runtime_version == null ||
      can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", var.agent_host_runtime_version))
    )
    error_message = "agent_host_runtime_version must be null or a three-part semver."
  }
}

variable "node_version" {
  description = "Node.js version installed on the host (three-part semver)."
  type        = string
  default     = "22.16.0"

  validation {
    condition = try(
      tonumber(split(".", var.node_version)[0]) * 1000 + tonumber(split(".", var.node_version)[1]) >= 22016,
      false,
    )
    error_message = "node_version must be at least 22.16.0."
  }
}
