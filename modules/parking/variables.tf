variable "name" {
  description = "Project name prefix (also the Project tag value of the host volumes)."
  type        = string
}

variable "region" {
  description = "AWS region."
  type        = string
}

variable "volume_parking" {
  description = "Contract output of modules/host (volume_parking)."
  type = object({
    enabled              = bool
    instance_id          = string
    instance_arn         = string
    availability_zone    = string
    kms_key_arn          = string
    root_device_name     = string
    data_device_name     = string
    root_volume_gb       = number
    data_volume_gb       = number
    root_volume_gb_param = string
    data_volume_gb_param = string
    root_volume_name     = string
    data_volume_name     = string
  })

  validation {
    condition     = var.volume_parking.enabled
    error_message = "modules/parking requires volume_parking.enabled (enable_volume_parking = true)."
  }
}

variable "alerts_topic_arn" {
  description = "SNS topic that receives failure and repair alerts."
  type        = string
}

variable "reconcile_schedule_expression" {
  description = "EventBridge schedule of the daily reconcile run."
  type        = string
  default     = "cron(0 9 * * ? *)"

  validation {
    condition     = startswith(var.reconcile_schedule_expression, "cron(") || startswith(var.reconcile_schedule_expression, "rate(")
    error_message = "reconcile_schedule_expression must be a cron(...) or rate(...) expression."
  }
}

variable "triggers_enabled" {
  description = "Kill switch for both EventBridge rules (the stopped event and the reconcile schedule)."
  type        = bool
  default     = true
}

variable "snapshot_recycle_bin_days" {
  description = "Days a deleted parking snapshot stays in the Recycle Bin."
  type        = number
  default     = 7

  validation {
    condition     = var.snapshot_recycle_bin_days >= 1 && var.snapshot_recycle_bin_days <= 365 && floor(var.snapshot_recycle_bin_days) == var.snapshot_recycle_bin_days
    error_message = "snapshot_recycle_bin_days must be a whole number between 1 and 365."
  }
}

variable "default_volume_initialization_rate_mibps" {
  description = "Default EBS volume initialization rate for restores in MiB/s; 0 disables it, otherwise 100-300."
  type        = number
  default     = 0

  validation {
    condition     = var.default_volume_initialization_rate_mibps == 0 || (var.default_volume_initialization_rate_mibps >= 100 && var.default_volume_initialization_rate_mibps <= 300 && floor(var.default_volume_initialization_rate_mibps) == var.default_volume_initialization_rate_mibps)
    error_message = "default_volume_initialization_rate_mibps must be 0 or a whole number between 100 and 300."
  }
}

variable "snapshot_keep_last" {
  description = "Verified cycle snapshots always kept per role, newest first (#63)."
  type        = number
  default     = 3

  validation {
    condition     = var.snapshot_keep_last == floor(var.snapshot_keep_last) && var.snapshot_keep_last >= 1 && var.snapshot_keep_last <= 20
    error_message = "snapshot_keep_last must be a whole number between 1 and 20."
  }
}

variable "snapshot_keep_daily_days" {
  description = "Keep the newest verified snapshot of each of the last N UTC days per role (#63)."
  type        = number
  default     = 7

  validation {
    condition     = var.snapshot_keep_daily_days == floor(var.snapshot_keep_daily_days) && var.snapshot_keep_daily_days >= 0 && var.snapshot_keep_daily_days <= 35
    error_message = "snapshot_keep_daily_days must be a whole number between 0 and 35."
  }
}

variable "snapshot_retention_dry_run" {
  description = "Plan and log snapshot retention without deleting anything (#63)."
  type        = bool
  default     = false
}

variable "snapshot_retention_max_deletes" {
  description = "Upper bound of snapshots deleted by one retention run (#63)."
  type        = number
  default     = 20

  validation {
    condition     = var.snapshot_retention_max_deletes == floor(var.snapshot_retention_max_deletes) && var.snapshot_retention_max_deletes >= 1 && var.snapshot_retention_max_deletes <= 100
    error_message = "snapshot_retention_max_deletes must be a whole number between 1 and 100."
  }
}

variable "tags" {
  description = "Tags applied to the module resources."
  type        = map(string)
  default     = {}
}
