data "aws_caller_identity" "current" {}

data "aws_iam_policy_document" "instance_assume_role" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "host" {
  name               = "${var.name}-host"
  assume_role_policy = data.aws_iam_policy_document.instance_assume_role.json
  tags               = var.tags
}

# Session Manager and Run Command are the only access path to the host.
resource "aws_iam_role_policy_attachment" "ssm_core" {
  role       = aws_iam_role.host.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

data "aws_iam_policy_document" "host" {
  statement {
    sid       = "ReadAgentHostParameters"
    actions   = ["ssm:GetParameter", "ssm:GetParameters", "ssm:GetParametersByPath"]
    resources = ["arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/agent-host/*"]
  }

  statement {
    sid       = "DecryptAgentHostKeyViaSsmOrS3"
    actions   = ["kms:Decrypt"]
    resources = [var.kms_key_arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ssm.${var.region}.amazonaws.com", "s3.${var.region}.amazonaws.com"]
    }
  }

  statement {
    sid       = "ReadHostBundle"
    actions   = ["s3:GetObject"]
    resources = ["arn:aws:s3:::${var.artifacts_bucket}/host-bundle/*"]
  }

  statement {
    #checkov:skip=CKV_AWS_356:PutMetricData does not support resource-level permissions
    sid       = "PublishAgentHostMetrics"
    actions   = ["cloudwatch:PutMetricData"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "cloudwatch:namespace"
      values   = ["AgentHost"]
    }
  }

  statement {
    sid       = "PublishAgentHostAlerts"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]
  }

  # The alerts topic is encrypted with the CMK; SNS needs a data key to publish.
  statement {
    sid       = "EncryptAlertsViaSns"
    actions   = ["kms:GenerateDataKey*", "kms:Decrypt"]
    resources = [var.kms_key_arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["sns.${var.region}.amazonaws.com"]
    }
  }

  dynamic "statement" {
    for_each = var.enable_cloudwatch_logs ? [1] : []

    content {
      sid       = "WriteAgentHostLogs"
      actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
      resources = ["arn:aws:logs:${var.region}:${data.aws_caller_identity.current.account_id}:log-group:/agent-host/*"]
    }
  }

  # The control app secrets must never be readable from the host, even through
  # AmazonSSMManagedInstanceCore (ssm:GetParameter on *).
  statement {
    sid    = "DenyControlAppSecrets"
    effect = "Deny"
    actions = [
      "ssm:GetParameter",
      "ssm:GetParameters",
      "ssm:GetParametersByPath",
      "ssm:GetParameterHistory",
    ]
    resources = [
      "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/agent-host/control",
      "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/agent-host/control/*",
    ]
  }

  # A recursive GetParametersByPath on a parent path can return children even
  # when they are denied by name. Deny the parent paths themselves (the host
  # only reads /agent-host/common and /agent-host/runtime/<rt>) and, as the
  # effective control, deny decrypting anything whose SSM encryption context
  # (PARAMETER_ARN) points at the control app parameters.
  statement {
    sid     = "DenyControlAppParentPathReads"
    effect  = "Deny"
    actions = ["ssm:GetParametersByPath"]
    resources = [
      "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/agent-host",
      "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/agent-host/",
    ]
  }

  statement {
    sid       = "DenyDecryptControlAppSecrets"
    effect    = "Deny"
    actions   = ["kms:Decrypt"]
    resources = [var.kms_key_arn]

    condition {
      test     = "StringLike"
      variable = "kms:EncryptionContext:PARAMETER_ARN"
      values = [
        "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/agent-host/control",
        "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/agent-host/control/*",
      ]
    }
  }

  # The remote start bearer token is only for the start Lambda, which has its
  # own role. Deny it to the host even though AmazonSSMManagedInstanceCore
  # grants ssm:GetParameter on *. The parent path denies above already block
  # recursive listing from /agent-host; the bare remote-start path covers a
  # GetParametersByPath on it.
  statement {
    sid    = "DenyRemoteStartToken"
    effect = "Deny"
    actions = [
      "ssm:GetParameter",
      "ssm:GetParameters",
      "ssm:GetParametersByPath",
      "ssm:GetParameterHistory",
    ]
    resources = [
      "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/agent-host/remote-start",
      "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/agent-host/remote-start/*",
    ]
  }

  # Effective control: SSM decrypts SecureStrings with PARAMETER_ARN in the
  # encryption context, so this covers every SSM API that returns the value.
  statement {
    sid       = "DenyDecryptRemoteStartToken"
    effect    = "Deny"
    actions   = ["kms:Decrypt"]
    resources = [var.kms_key_arn]

    condition {
      test     = "StringLike"
      variable = "kms:EncryptionContext:PARAMETER_ARN"
      values = [
        "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/agent-host/remote-start",
        "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/agent-host/remote-start/*",
      ]
    }
  }
}

resource "aws_iam_role_policy" "host" {
  name   = "${var.name}-host"
  role   = aws_iam_role.host.id
  policy = data.aws_iam_policy_document.host.json
}

resource "aws_iam_instance_profile" "host" {
  name = "${var.name}-host"
  role = aws_iam_role.host.name
  tags = var.tags
}
