output "state_bucket" {
  description = "S3 bucket that stores the prod Terraform state."
  value       = aws_s3_bucket.state.id
}

output "artifacts_bucket" {
  description = "S3 bucket that stores host bundles."
  value       = aws_s3_bucket.artifacts.id
}

output "kms_key_arn" {
  description = "ARN of the shared agent-host CMK."
  value       = aws_kms_key.agent_host.arn
}

output "gha_role_arns" {
  description = "GitHub OIDC role ARNs by purpose (empty when OIDC is disabled)."
  value       = { for name, role in aws_iam_role.gha : name => role.arn }
}

output "backend_hcl" {
  description = "Content for envs/prod/backend.hcl. Write it to a gitignored file."
  value       = <<-EOT
    bucket         = "${aws_s3_bucket.state.id}"
    key            = "envs/prod/terraform.tfstate"
    region         = "${var.region}"
    encrypt        = true
    use_lockfile   = true
  EOT
}
