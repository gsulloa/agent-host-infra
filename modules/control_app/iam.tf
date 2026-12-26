data "aws_iam_policy_document" "assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "control" {
  # With volume parking starts go through the restore state machine (#61).
  statement {
    sid       = "StartStopInstance"
    actions   = var.volume_parking_enabled ? ["ec2:StopInstances"] : ["ec2:StartInstances", "ec2:StopInstances"]
    resources = [var.instance_arn]
  }

  # Describe* calls do not support resource-level permissions.
  statement {
    sid       = "DescribeInstance"
    actions   = ["ec2:DescribeInstances", "ssm:DescribeInstanceInformation"]
    resources = ["*"]
  }

  statement {
    sid       = "PinTagOnly"
    actions   = ["ec2:CreateTags"]
    resources = [var.instance_arn]

    condition {
      test     = "ForAllValues:StringEquals"
      variable = "aws:TagKeys"
      values   = ["IdleShutdown"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/IdleShutdown"
      values   = ["enabled", "disabled"]
    }
  }

  statement {
    sid     = "SendFixedDocuments"
    actions = ["ssm:SendCommand"]
    resources = [
      var.instance_arn,
      aws_ssm_document.remote_status.arn,
      aws_ssm_document.remote_hold.arn,
      aws_ssm_document.remote_stop.arn,
    ]
  }

  # GetCommandInvocation has no resource-level permissions; the handler only
  # reads CommandIds it created in the same invocation.
  statement {
    sid       = "ReadOwnCommandResult"
    actions   = ["ssm:GetCommandInvocation"]
    resources = ["*"]
  }

  statement {
    sid       = "ReadControlSecrets"
    actions   = ["ssm:GetParameter"]
    resources = [local.token_param_arn, local.session_key_param_arn]
  }

  statement {
    sid       = "DecryptViaSsm"
    actions   = ["kms:Decrypt"]
    resources = [var.kms_key_arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ssm.${var.region}.amazonaws.com"]
    }
  }

  statement {
    sid       = "DecryptEnvironment"
    actions   = ["kms:Decrypt"]
    resources = [var.kms_key_arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["lambda.${var.region}.amazonaws.com"]
    }
  }

  # StartInstances with CMK-encrypted volumes may require a grant from the
  # caller. Confirm in the human acceptance; remove if not needed. With volume
  # parking the app no longer starts instances (#61).
  dynamic "statement" {
    for_each = var.volume_parking_enabled ? [] : [1]

    content {
      sid       = "StartEncryptedVolumes"
      actions   = ["kms:CreateGrant"]
      resources = [var.kms_key_arn]

      condition {
        test     = "Bool"
        variable = "kms:GrantIsForAWSResource"
        values   = ["true"]
      }

      condition {
        test     = "StringEquals"
        variable = "kms:ViaService"
        values   = ["ec2.${var.region}.amazonaws.com"]
      }
    }
  }

  statement {
    sid       = "Logs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.control.arn}:*"]
  }
}

resource "aws_iam_role" "control" {
  name               = "${var.name}-control"
  assume_role_policy = data.aws_iam_policy_document.assume.json
  tags               = var.tags
}

resource "aws_iam_role_policy" "control" {
  name   = "${var.name}-control"
  role   = aws_iam_role.control.id
  policy = data.aws_iam_policy_document.control.json
}

# Volume parking (#61): the app may only start and list restore executions of
# the parking state machine. Separate from the policy above so that with the flag
# off no existing policy changes.
resource "aws_iam_role_policy" "parking" {
  count = var.volume_parking_enabled ? 1 : 0

  name = "${var.name}-control-parking"
  role = aws_iam_role.control.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid      = "StartRestoreExecution"
      Effect   = "Allow"
      Action   = ["states:ListExecutions", "states:StartExecution"]
      Resource = var.parking_state_machine_arn
    }]
  })
}
