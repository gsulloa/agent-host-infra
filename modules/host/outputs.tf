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
  description = "Persistent data EBS volume id."
  value       = aws_ebs_volume.data.id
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
  value       = one(aws_ssm_parameter.remote_start_token[*].name)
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
