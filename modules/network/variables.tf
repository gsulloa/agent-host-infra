variable "name" {
  description = "Base name for network resources."
  type        = string
}

variable "vpc_cidr" {
  description = "CIDR block for the dedicated VPC."
  type        = string
  default     = "10.42.0.0/16"

  validation {
    condition     = can(cidrhost(var.vpc_cidr, 0))
    error_message = "vpc_cidr must be a valid CIDR block."
  }
}

variable "subnet_cidr" {
  description = "CIDR block for the single public subnet."
  type        = string
  default     = "10.42.1.0/24"

  validation {
    condition     = can(cidrhost(var.subnet_cidr, 0))
    error_message = "subnet_cidr must be a valid CIDR block."
  }
}

variable "runtime_extra_egress" {
  description = "Extra outbound rules from the runtime manifest, formatted as tcp:PORT or udp:PORT."
  type        = list(string)
  default     = []

  validation {
    condition = alltrue([
      for rule in var.runtime_extra_egress :
      can(regex("^(tcp|udp):[0-9]{1,5}$", rule))
    ])
    error_message = "runtime_extra_egress entries must look like tcp:11434 or udp:41641."
  }
}

variable "tags" {
  description = "Tags applied to every network resource."
  type        = map(string)
  default     = {}
}
