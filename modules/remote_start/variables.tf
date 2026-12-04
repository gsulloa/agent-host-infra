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
