output "instance_id" {
  description = "EC2 instance id."
  value       = aws_instance.host.id
}

output "instance_arn" {
  description = "EC2 instance ARN."
  value       = aws_instance.host.arn
}

output "instance_az" {
  description = "Availability zone of the host."
  value       = aws_instance.host.availability_zone
}

output "data_volume_id" {
  description = "Terraform-managed data volume id (live volumes only). Null with enable_volume_parking: the Step Function owns the volumes."
  value       = one(aws_ebs_volume.data_live[*].id)
}

output "volume_parking" {
  description = "Volume parking contract for the Step Function and start paths (#60, #61)."
  value = {
    enabled              = var.enable_volume_parking
    instance_id          = aws_instance.host.id
    instance_arn         = aws_instance.host.arn
    availability_zone    = aws_instance.host.availability_zone
    kms_key_arn          = var.kms_key_arn
    root_device_name     = local.root_device_name
    data_device_name     = local.data_device_name
    root_volume_gb       = var.root_volume_gb
    data_volume_gb       = var.data_volume_gb
    root_volume_gb_param = "/agent-host/config/root_volume_gb"
    data_volume_gb_param = "/agent-host/config/data_volume_gb"
    root_volume_name     = "${var.name}-root"
    data_volume_name     = "${var.name}-data"
  }
}

output "security_group_id" {
  description = "Egress-only security group id."
  value       = var.security_group_id
}

output "runtime" {
  description = "Active runtime name."
  value       = var.runtime
}

output "runtime_local_ports" {
  description = "Local ports exposed by the runtime adapter."
  value       = local.runtime_local_ports
}

output "alerts_topic_arn" {
  description = "SNS topic for host alerts."
  value       = aws_sns_topic.alerts.arn
}

output "remote_start_token_param" {
  description = "SSM parameter that holds the remote-start token, or null when disabled."
  value       = var.enable_remote_start ? local.remote_start_token_param_name : null
}

output "secret_parameter_names" {
  description = "SecureString parameters created out of band with the documented helpers. Names only; Terraform never manages or reads their values."
  value       = local.secret_parameter_names
}

output "estimated_hourly_usd" {
  description = "Reference hourly price used for status output."
  value       = var.instance_hourly_usd
}

output "ssm_session_command" {
  description = "SSM Session Manager command to open a shell."
  value       = "aws ssm start-session --target ${aws_instance.host.id} --region ${var.region}"
}

output "ssh_config_snippet" {
  description = "Optional ~/.ssh/config snippet that tunnels SSH over SSM."
  value       = <<-EOT
    Host ${var.name}
      User agent
      ProxyCommand sh -c "aws ssm start-session --target ${aws_instance.host.id} --document-name AWS-StartSSHSession --parameters 'portNumber=%p'"
  EOT
}
