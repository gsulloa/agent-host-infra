output "instance_id" {
  description = "EC2 instance id for the agent host."
  value       = module.host.instance_id
}

output "region" {
  description = "AWS region."
  value       = var.region
}

output "runtime" {
  description = "Active runtime adapter."
  value       = module.host.runtime
}

output "data_volume_id" {
  description = "Terraform-managed data volume id; null with volume parking (prod since #64)."
  value       = module.host.data_volume_id
}

output "volume_parking" {
  description = "Volume parking contract for the Step Function and start paths (#60, #61)."
  value       = module.host.volume_parking
}

output "volume_parking_state_machine_arn" {
  description = "ARN of the volume parking Step Function (#60; null while enable_volume_parking = false)."
  value       = one(module.parking[*].state_machine_arn)
}

output "volume_parking_table_name" {
  description = "Name of the volume parking DynamoDB table (#60; null while enable_volume_parking = false)."
  value       = one(module.parking[*].table_name)
}

output "ssm_session_command" {
  description = "SSM Session Manager command to open a shell on the host."
  value       = module.host.ssm_session_command
}

output "ssh_config_snippet" {
  description = "Optional ~/.ssh/config snippet that tunnels SSH over SSM."
  value       = module.host.ssh_config_snippet
}

output "alerts_topic_arn" {
  description = "SNS topic for host alerts."
  value       = module.host.alerts_topic_arn
}

output "artifacts_bucket" {
  description = "S3 bucket that stores host bundles."
  value       = data.aws_s3_bucket.artifacts.bucket
}

output "estimated_hourly_usd" {
  description = "Reference hourly price used for status output."
  value       = module.host.estimated_hourly_usd
}

output "runtime_local_ports" {
  description = "Local ports exposed by the runtime adapter."
  value       = module.host.runtime_local_ports
}

output "remote_start_url" {
  description = "Lambda Function URL for remote start, or null when disabled."
  value       = try(module.remote_start[0].function_url, null)
  sensitive   = true
}

output "remote_start_token_param" {
  description = "SSM parameter that holds the remote-start token."
  value       = module.host.remote_start_token_param
}

output "control_app_url" {
  description = "Function URL of the phone control app, or null when disabled."
  value       = try(module.control_app[0].function_url, null)
  sensitive   = true
}

output "control_app_token_param" {
  description = "SSM parameter that holds the control app pairing token."
  value       = try(module.control_app[0].token_param_name, null)
}

output "control_app_session_key_param" {
  description = "SSM parameter that holds the control app cookie signing key."
  value       = try(module.control_app[0].session_key_param_name, null)
}

output "secret_parameter_names" {
  description = "SecureString parameters a human creates out of band with put_agent_secret or put_control_secret. Names only; never values."
  value = concat(
    module.host.secret_parameter_names,
    try([module.control_app[0].token_param_name, module.control_app[0].session_key_param_name], []),
  )
}
