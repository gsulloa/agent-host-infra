data "archive_file" "host" {
  type        = "tar.gz"
  source_dir  = "${path.module}/../../host"
  output_path = "${path.root}/.terraform/host-bundle.tar.gz"

  excludes = [
    "runtimes/*/tests/*",
    "runtimes/*/fixtures/*",
  ]
}

# The object key is the archive sha256, so a new bundle gets a new key without
# rewriting user_data. The instance reads the active key from SSM at boot.
resource "aws_s3_object" "host_bundle" {
  bucket                 = var.artifacts_bucket
  key                    = "host-bundle/${data.archive_file.host.output_sha256}.tar.gz"
  source                 = data.archive_file.host.output_path
  content_type           = "application/gzip"
  server_side_encryption = "aws:kms"
  kms_key_id             = var.kms_key_arn
  tags                   = var.tags

  # The key changes with the hash, so the new object never collides with the
  # old one. Create it first so a failed replacement keeps the current bundle.
  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_ssm_parameter" "bundle_key" {
  #checkov:skip=CKV2_AWS_34:Non-secret S3 object key stored as String; the object itself is SSE-KMS
  name  = "/agent-host/config/bundle_key"
  type  = "String"
  value = aws_s3_object.host_bundle.key
  tags  = var.tags
}
