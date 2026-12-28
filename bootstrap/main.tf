provider "aws" {
  region = var.region

  default_tags {
    tags = var.tags
  }
}

data "aws_caller_identity" "current" {}

locals {
  account_id       = data.aws_caller_identity.current.account_id
  state_bucket     = "${local.account_id}-${var.name}-tfstate"
  artifacts_bucket = "${local.account_id}-${var.name}-artifacts"

  github_oidc_url = "https://token.actions.githubusercontent.com"

  # Trust subjects per role: pull request plans, prod-environment applies and
  # main-branch remote starts. CI is not enabled yet; the roles are inert until
  # scoped policies are attached.
  gha_roles = {
    plan = {
      subject     = "repo:${var.github_repo}:pull_request"
      description = "Terraform plan on pull requests"
    }
    apply = {
      subject     = "repo:${var.github_repo}:environment:prod"
      description = "Terraform apply from the prod environment"
    }
    start = {
      subject     = "repo:${var.github_repo}:ref:refs/heads/main"
      description = "Remote host start from main"
    }
  }
}

# ---------------------------------------------------------------------------
# KMS key shared by state, artifacts, root/data volumes and parameter secrets.
# ---------------------------------------------------------------------------

resource "aws_kms_key" "agent_host" {
  description             = "Agent host CMK (state, artifacts, EBS and SSM SecureString)"
  enable_key_rotation     = true
  deletion_window_in_days = 30
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "EnableAccountIAMPermissions"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${local.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        Sid       = "EncryptProjectLogs"
        Effect    = "Allow"
        Principal = { Service = "logs.${var.region}.amazonaws.com" }
        Action    = ["kms:Encrypt", "kms:Decrypt", "kms:ReEncrypt*", "kms:GenerateDataKey*", "kms:DescribeKey"]
        Resource  = "*"
        Condition = {
          ArnLike = {
            "kms:EncryptionContext:aws:logs:arn" = [
              "arn:aws:logs:${var.region}:${local.account_id}:log-group:/aws/lambda/${var.name}-*",
              "arn:aws:logs:${var.region}:${local.account_id}:log-group:/agent-host/*",
            ]
          }
        }
      },
      # CloudWatch alarms and EventBridge rules publish to the alerts SNS topic,
      # which is encrypted with this key; SNS calls KMS on their behalf.
      # CloudWatch is scoped to this account and to project-named alarms
      # (confused deputy); if deliveries fail with KMS AccessDenied, drop
      # aws:SourceArn first. EventBridge has no Condition on purpose: AWS
      # documents aws:SourceAccount/SourceArn/SourceOrgID as unsupported in
      # the KMS policy for EventBridge-to-encrypted-topic delivery. The topic
      # policy still limits who may publish.
      {
        Sid       = "AllowCloudWatchAlarmsViaSns"
        Effect    = "Allow"
        Principal = { Service = "cloudwatch.amazonaws.com" }
        Action    = ["kms:Decrypt", "kms:GenerateDataKey*"]
        Resource  = "*"
        Condition = {
          StringEquals = { "aws:SourceAccount" = local.account_id }
          ArnLike      = { "aws:SourceArn" = "arn:aws:cloudwatch:${var.region}:${local.account_id}:alarm:${var.name}-*" }
        }
      },
      {
        Sid       = "AllowEventBridgeRulesViaSns"
        Effect    = "Allow"
        Principal = { Service = "events.amazonaws.com" }
        Action    = ["kms:Decrypt", "kms:GenerateDataKey*"]
        Resource  = "*"
      },
    ]
  })

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_kms_alias" "agent_host" {
  name          = "alias/${var.name}"
  target_key_id = aws_kms_key.agent_host.key_id
}

# ---------------------------------------------------------------------------
# Terraform state bucket.
# ---------------------------------------------------------------------------

#trivy:ignore:AVD-AWS-0089:Versioning, SSE-KMS and public access block are enabled; access logs are out of scope
resource "aws_s3_bucket" "state" {
  #checkov:skip=CKV_AWS_18:Server access logs are out of scope (cost: a log bucket); the bucket is private, versioned, SSE-KMS and TLS-only, and CloudTrail covers management events
  #checkov:skip=CKV_AWS_144:Cross-region replication is an intentional cost control; versioning and prevent_destroy protect the state
  #checkov:skip=CKV2_AWS_62:No consumer for S3 event notifications; nothing reacts to object changes in this bucket
  bucket = local.state_bucket

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.agent_host.arn
    }

    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

data "aws_iam_policy_document" "state_tls_only" {
  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.state.arn, "${aws_s3_bucket.state.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "state" {
  bucket = aws_s3_bucket.state.id
  policy = data.aws_iam_policy_document.state_tls_only.json
}

# Noncurrent state versions expire after var.state_noncurrent_version_days:
# they keep a recovery window after a bad apply without retaining old states
# (which may hold secrets written before #18) forever. The current version is
# never expired or transitioned; versioning and prevent_destroy stay as above.
resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    id     = "expire-noncurrent-versions"
    status = "Enabled"
    filter {}

    noncurrent_version_expiration {
      noncurrent_days = var.state_noncurrent_version_days
    }
  }

  rule {
    id     = "remove-expired-delete-markers"
    status = "Enabled"
    filter {}

    expiration {
      expired_object_delete_marker = true
    }
  }

  rule {
    id     = "abort-incomplete-multipart-uploads"
    status = "Enabled"
    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}

# ---------------------------------------------------------------------------
# Artifacts bucket (host bundles).
# ---------------------------------------------------------------------------

#trivy:ignore:AVD-AWS-0089:Versioning, SSE-KMS and public access block are enabled; access logs are out of scope
resource "aws_s3_bucket" "artifacts" {
  #checkov:skip=CKV_AWS_18:Server access logs are out of scope (cost: a log bucket); the bucket is private, versioned, SSE-KMS and TLS-only, and CloudTrail covers management events
  #checkov:skip=CKV_AWS_144:Cross-region replication is an intentional cost control; bundles are rebuilt from the repository
  #checkov:skip=CKV2_AWS_62:No consumer for S3 event notifications; nothing reacts to object changes in this bucket
  bucket = local.artifacts_bucket

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_versioning" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.agent_host.arn
    }

    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "artifacts" {
  bucket                  = aws_s3_bucket.artifacts.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

data "aws_iam_policy_document" "artifacts_tls_only" {
  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.artifacts.arn, "${aws_s3_bucket.artifacts.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id
  policy = data.aws_iam_policy_document.artifacts_tls_only.json
}

resource "aws_s3_bucket_lifecycle_configuration" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  rule {
    id     = "expire-noncurrent-versions"
    status = "Enabled"
    filter {}

    noncurrent_version_expiration {
      noncurrent_days = 30
    }
  }

  rule {
    id     = "abort-incomplete-multipart-uploads"
    status = "Enabled"
    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}

# ---------------------------------------------------------------------------
# GitHub OIDC provider and roles (prepared for a future CI activation).
# ---------------------------------------------------------------------------

data "tls_certificate" "github" {
  count = var.enable_github_oidc && var.create_github_oidc_provider ? 1 : 0
  url   = local.github_oidc_url
}

resource "aws_iam_openid_connect_provider" "github" {
  count           = var.enable_github_oidc && var.create_github_oidc_provider ? 1 : 0
  url             = local.github_oidc_url
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = [data.tls_certificate.github[0].certificates[0].sha1_fingerprint]
}

data "aws_iam_openid_connect_provider" "github" {
  count = var.enable_github_oidc && !var.create_github_oidc_provider ? 1 : 0
  url   = local.github_oidc_url
}

locals {
  oidc_provider_arns = concat(
    aws_iam_openid_connect_provider.github[*].arn,
    data.aws_iam_openid_connect_provider.github[*].arn,
  )
  oidc_provider_arn = length(local.oidc_provider_arns) > 0 ? local.oidc_provider_arns[0] : null
}

data "aws_iam_policy_document" "gha_trust" {
  for_each = var.enable_github_oidc ? local.gha_roles : {}

  statement {
    sid     = "GitHubActionsWebIdentity"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [local.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = [each.value.subject]
    }
  }
}

# Intentionally no policies are attached while CI is disabled: an unused
# credential-less role is safer than a broad role nobody reviews. Attach scoped
# policies when workflows are added in a future issue.
resource "aws_iam_role" "gha" {
  for_each           = var.enable_github_oidc ? local.gha_roles : {}
  name               = "${var.name}-gha-${each.key}"
  description        = each.value.description
  assume_role_policy = data.aws_iam_policy_document.gha_trust[each.key].json
}
