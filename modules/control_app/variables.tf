variable "name" {
  description = "Base name for the Lambda, role, documents and log group."
  type        = string
}

variable "region" {
  description = "AWS region used to build ARNs."
  type        = string
}

variable "instance_id" {
  description = "EC2 instance id the app may control."
  type        = string
}

variable "instance_arn" {
  description = "ARN of the EC2 instance the app may control."
  type        = string
}

variable "kms_key_arn" {
  description = "KMS key that encrypts the secrets, the Lambda environment and the log group."
  type        = string
}

variable "alerts_topic_arn" {
  description = "SNS topic ARN notified by the auth-failure alarm (encrypted with the CMK)."
  type        = string
}

variable "instance_hourly_usd" {
  description = "Reference hourly price used for cost estimates."
  type        = number

  validation {
    condition     = var.instance_hourly_usd >= 0
    error_message = "instance_hourly_usd must not be negative."
  }
}

variable "ebs_gb" {
  description = "Total EBS size (root plus data) used for the monthly estimate."
  type        = number

  validation {
    condition     = var.ebs_gb > 0
    error_message = "ebs_gb must be greater than zero."
  }
}

variable "ebs_gb_month_usd" {
  description = "gp3 price per GB-month used for the monthly estimate."
  type        = number
  default     = 0.08

  validation {
    condition     = var.ebs_gb_month_usd >= 0
    error_message = "ebs_gb_month_usd must not be negative."
  }
}

variable "max_uptime_hours" {
  description = "Host max uptime in hours (0 disables); shown in the app."
  type        = number

  validation {
    condition     = var.max_uptime_hours >= 0
    error_message = "max_uptime_hours must not be negative."
  }
}

variable "max_hold_hours" {
  description = "Longest hold the app accepts, in hours."
  type        = number
  default     = 12

  validation {
    condition     = var.max_hold_hours == floor(var.max_hold_hours) && var.max_hold_hours >= 1 && var.max_hold_hours <= 12
    error_message = "max_hold_hours must be an integer between 1 and 12."
  }
}

variable "session_days" {
  description = "Lifetime of a session cookie in days (not sliding)."
  type        = number
  default     = 30

  validation {
    condition     = var.session_days == floor(var.session_days) && var.session_days >= 1 && var.session_days <= 90
    error_message = "session_days must be an integer between 1 and 90."
  }
}

variable "paused" {
  description = "Kill switch: reserved concurrency 0 makes the Function URL answer 429."
  type        = bool
  default     = false
}

variable "runtime_local_ports" {
  description = "Local ports of the runtime, shown as port-forward commands."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for port in var.runtime_local_ports : can(regex("^[0-9]{1,5}$", port))])
    error_message = "runtime_local_ports must contain only numeric ports."
  }
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default     = {}
}

variable "volume_parking_enabled" {
  description = "Volume parking (#58): /api/start starts the restore state machine instead of StartInstances."
  type        = bool
  default     = false

  validation {
    condition     = !var.volume_parking_enabled || var.parking_state_machine_arn != null
    error_message = "volume_parking_enabled requires parking_state_machine_arn."
  }
}

variable "parking_state_machine_arn" {
  description = "ARN of the volume parking state machine (#60), or null while parking is off."
  type        = string
  default     = null
  nullable    = true

  validation {
    condition     = var.parking_state_machine_arn == null || can(regex("^arn:aws[a-zA-Z-]*:states:[a-z0-9-]+:[0-9]{12}:stateMachine:[A-Za-z0-9_-]{1,80}$", var.parking_state_machine_arn))
    error_message = "parking_state_machine_arn must be a Step Functions state machine ARN."
  }
}

variable "parking_table_name" {
  description = "Volume parking DynamoDB table (#60) read for state and history, or null while parking is off."
  type        = string
  default     = null
  nullable    = true
}

variable "parking_table_arn" {
  description = "ARN of the volume parking DynamoDB table (#60), or null while parking is off."
  type        = string
  default     = null
  nullable    = true

  validation {
    condition     = var.parking_table_arn == null || can(regex("^arn:aws[a-zA-Z-]*:dynamodb:[a-z0-9-]+:[0-9]{12}:table/[A-Za-z0-9_.-]{3,255}$", var.parking_table_arn))
    error_message = "parking_table_arn must be a DynamoDB table ARN."
  }

  validation {
    condition     = !var.volume_parking_enabled || (var.parking_table_arn != null && var.parking_table_name != null)
    error_message = "volume_parking_enabled requires parking_table_name and parking_table_arn."
  }
}

variable "schedule_max_days" {
  description = "Furthest one-shot scheduled start the app accepts, in days."
  type        = number
  default     = 7

  validation {
    condition     = var.schedule_max_days == floor(var.schedule_max_days) && var.schedule_max_days >= 1 && var.schedule_max_days <= 14
    error_message = "schedule_max_days must be an integer between 1 and 14."
  }
}

variable "fast_start_rate_mibps" {
  description = "EBS volume initialization rate used by the fast start switch (MiB/s)."
  type        = number
  default     = 300

  validation {
    condition     = var.fast_start_rate_mibps == floor(var.fast_start_rate_mibps) && var.fast_start_rate_mibps >= 100 && var.fast_start_rate_mibps <= 300
    error_message = "fast_start_rate_mibps must be an integer between 100 and 300."
  }
}

variable "volume_init_usd_per_gib" {
  description = "Price per GiB of the EBS provisioned volume initialization rate, for the fast start estimate. Null shows the price as not configured."
  type        = number
  default     = null
  nullable    = true

  validation {
    condition     = var.volume_init_usd_per_gib == null || try(var.volume_init_usd_per_gib >= 0, false)
    error_message = "volume_init_usd_per_gib must be null or not negative."
  }
}

variable "snapshot_gb_month_usd" {
  description = "EBS snapshot price per GB-month for the parked cost estimate."
  type        = number
  default     = 0.05

  validation {
    condition     = var.snapshot_gb_month_usd >= 0
    error_message = "snapshot_gb_month_usd must not be negative."
  }
}

variable "ready_email_enabled" {
  description = "Whether the alerts topic has an email subscription (shown in the app; no secret)."
  type        = bool
  default     = false
}
