variable "name" {
  description = "Base name for the Lambda, role and log group."
  type        = string
}

variable "region" {
  description = "AWS region used to build ARNs."
  type        = string
}

variable "instance_id" {
  description = "EC2 instance id the function may start."
  type        = string
}

variable "instance_arn" {
  description = "ARN of the EC2 instance the function may start."
  type        = string
}

variable "token_param_name" {
  description = "SSM SecureString parameter that holds the bearer token."
  type        = string

  validation {
    condition     = startswith(var.token_param_name, "/")
    error_message = "token_param_name must be an absolute SSM parameter name."
  }
}

variable "kms_key_arn" {
  description = "KMS key used to decrypt the token parameter through SSM."
  type        = string
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default     = {}
}

variable "volume_parking_enabled" {
  description = "Volume parking (#58): POST starts the restore state machine instead of StartInstances."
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
