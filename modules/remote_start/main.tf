data "aws_caller_identity" "current" {}

data "archive_file" "lambda" {
  type        = "zip"
  source_file = "${path.module}/../../lambda/start.py"
  output_path = "${path.module}/.terraform/agent-host-start.zip"
}

locals {
  token_param_arn = "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter${var.token_param_name}"
}

data "aws_iam_policy_document" "assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "lambda" {
  # With volume parking every start goes through the restore state machine (#61).
  dynamic "statement" {
    for_each = var.volume_parking_enabled ? [] : [1]

    content {
      sid       = "StartInstance"
      actions   = ["ec2:StartInstances"]
      resources = [var.instance_arn]
    }
  }

  # DescribeInstances does not support resource-level permissions.
  statement {
    sid       = "DescribeInstance"
    actions   = ["ec2:DescribeInstances"]
    resources = ["*"]
  }

  statement {
    sid       = "ReadToken"
    actions   = ["ssm:GetParameter"]
    resources = [local.token_param_arn]
  }

  statement {
    sid       = "DecryptToken"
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

  statement {
    sid       = "Logs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.lambda.arn}:*"]
  }
}

resource "aws_cloudwatch_log_group" "lambda" {
  #checkov:skip=CKV_AWS_338:14-day retention is an intentional cost control
  name              = "/aws/lambda/${var.name}-start"
  retention_in_days = 14
  kms_key_id        = var.kms_key_arn
  tags              = var.tags
}

resource "aws_iam_role" "lambda" {
  name               = "${var.name}-start"
  assume_role_policy = data.aws_iam_policy_document.assume.json
  tags               = var.tags
}

resource "aws_iam_role_policy" "lambda" {
  name   = "${var.name}-start"
  role   = aws_iam_role.lambda.id
  policy = data.aws_iam_policy_document.lambda.json
}

# Volume parking (#61): the function may only start and list restore executions
# of the parking state machine. Separate from the policy above so that with the
# flag off no existing policy changes.
resource "aws_iam_role_policy" "parking" {
  count = var.volume_parking_enabled ? 1 : 0

  name = "${var.name}-start-parking"
  role = aws_iam_role.lambda.id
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

#trivy:ignore:AVD-AWS-0066:X-Ray tracing is an intentional cost control
resource "aws_lambda_function" "start" {
  #checkov:skip=CKV_AWS_50:X-Ray tracing is an intentional cost control
  #checkov:skip=CKV_AWS_116:Synchronous idempotent invocation; a DLQ does not apply
  #checkov:skip=CKV_AWS_117:The function does not need a VPC; that would require NAT or endpoints
  #checkov:skip=CKV_AWS_272:Code signing does not apply to this internal function
  #checkov:skip=CKV_AWS_301:Public Function URL is by design; the handler enforces the bearer token
  function_name                  = "${var.name}-start"
  role                           = aws_iam_role.lambda.arn
  runtime                        = "python3.12"
  handler                        = "start.handler"
  architectures                  = ["arm64"]
  memory_size                    = 128
  timeout                        = 10
  reserved_concurrent_executions = 1
  kms_key_arn                    = var.kms_key_arn
  filename                       = data.archive_file.lambda.output_path
  source_code_hash               = data.archive_file.lambda.output_base64sha256
  tags                           = var.tags

  environment {
    variables = merge(
      {
        INSTANCE_ID      = var.instance_id
        TOKEN_PARAM_NAME = var.token_param_name
      },
      var.volume_parking_enabled ? { PARKING_STATE_MACHINE_ARN = var.parking_state_machine_arn } : {},
    )
  }

  depends_on = [
    aws_cloudwatch_log_group.lambda,
    aws_iam_role_policy.lambda,
    aws_iam_role_policy.parking,
  ]
}

resource "aws_lambda_function_url" "start" {
  #checkov:skip=CKV_AWS_258:AuthType NONE is by design; the handler enforces the bearer token
  function_name      = aws_lambda_function.start.function_name
  authorization_type = "NONE"
  invoke_mode        = "BUFFERED"
}

resource "aws_lambda_permission" "url" {
  #checkov:skip=CKV_AWS_301:Public Function URL is by design; the handler enforces the bearer token
  statement_id           = "AllowFunctionUrl"
  action                 = "lambda:InvokeFunctionUrl"
  function_name          = aws_lambda_function.start.function_name
  principal              = "*"
  function_url_auth_type = "NONE"
}

resource "aws_lambda_permission" "url_invoke" {
  #checkov:skip=CKV_AWS_301:URL-only invocation; the handler enforces the bearer token
  statement_id             = "AllowInvokeViaFunctionUrl"
  action                   = "lambda:InvokeFunction"
  function_name            = aws_lambda_function.start.function_name
  principal                = "*"
  invoked_via_function_url = true
}
