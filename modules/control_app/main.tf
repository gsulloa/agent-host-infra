data "aws_caller_identity" "current" {}

locals {
  token_param_name       = "/agent-host/control/token"
  session_key_param_name = "/agent-host/control/session_key"
  function_name          = "${var.name}-control"
  remote_bin             = "/opt/agent-host/core/bin/agent-host-remote"

  token_param_arn       = "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter${local.token_param_name}"
  session_key_param_arn = "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter${local.session_key_param_name}"
}

data "archive_file" "control" {
  type        = "zip"
  source_dir  = "${path.module}/../../lambda/control"
  output_path = "${path.module}/.terraform/agent-host-control.zip"
  excludes    = ["README.md", "__pycache__", "**/__pycache__/**", "**/*.pyc"]
}

resource "aws_cloudwatch_log_group" "control" {
  #checkov:skip=CKV_AWS_338:14-day retention is an intentional cost control
  # The bootstrap CMK policy allows CloudWatch Logs for /aws/lambda/<name>-*.
  name              = "/aws/lambda/${var.name}-control"
  retention_in_days = 14
  kms_key_id        = var.kms_key_arn
  tags              = var.tags
}

#trivy:ignore:AVD-AWS-0066:X-Ray tracing is an intentional cost control
resource "aws_lambda_function" "control" {
  #checkov:skip=CKV_AWS_50:X-Ray tracing is an intentional cost control
  #checkov:skip=CKV_AWS_116:Synchronous invocation; a DLQ does not apply
  #checkov:skip=CKV_AWS_117:The function does not need a VPC; that would require NAT or endpoints
  #checkov:skip=CKV_AWS_272:Code signing does not apply to this internal function
  #checkov:skip=CKV_AWS_301:Public Function URL is by design; the handler enforces the session cookie
  function_name                  = local.function_name
  role                           = aws_iam_role.control.arn
  runtime                        = "python3.12"
  handler                        = "app.handler"
  architectures                  = ["arm64"]
  memory_size                    = 256
  timeout                        = 15
  reserved_concurrent_executions = var.paused ? 0 : 2
  kms_key_arn                    = var.kms_key_arn
  filename                       = data.archive_file.control.output_path
  source_code_hash               = data.archive_file.control.output_base64sha256
  tags                           = var.tags

  environment {
    variables = merge(
      {
        INSTANCE_ID            = var.instance_id
        TOKEN_PARAM_NAME       = local.token_param_name
        SESSION_KEY_PARAM_NAME = local.session_key_param_name
        DOC_STATUS             = aws_ssm_document.remote_status.name
        DOC_HOLD               = aws_ssm_document.remote_hold.name
        DOC_STOP               = aws_ssm_document.remote_stop.name
        HOURLY_USD             = tostring(var.instance_hourly_usd)
        EBS_GB                 = tostring(var.ebs_gb)
        EBS_GB_MONTH_USD       = tostring(var.ebs_gb_month_usd)
        MAX_UPTIME_HOURS       = tostring(var.max_uptime_hours)
        MAX_HOLD_HOURS         = tostring(var.max_hold_hours)
        SESSION_DAYS           = tostring(var.session_days)
        RUNTIME_LOCAL_PORTS    = join(",", var.runtime_local_ports)
        HOST_ALIAS             = var.name
      },
      var.volume_parking_enabled ? { PARKING_STATE_MACHINE_ARN = var.parking_state_machine_arn } : {},
      var.volume_parking_enabled ? local.parking_ux_env : {},
    )
  }

  depends_on = [
    aws_cloudwatch_log_group.control,
    aws_iam_role_policy.control,
    aws_iam_role_policy.parking,
    aws_iam_role_policy.parking_ux,
  ]

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_lambda_function_url" "control" {
  #checkov:skip=CKV_AWS_258:AuthType NONE is by design; the handler enforces the session cookie
  function_name      = aws_lambda_function.control.function_name
  authorization_type = "NONE"
  invoke_mode        = "BUFFERED"

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_lambda_permission" "url" {
  #checkov:skip=CKV_AWS_301:Public Function URL is by design; the handler enforces the session cookie
  statement_id           = "AllowFunctionUrl"
  action                 = "lambda:InvokeFunctionUrl"
  function_name          = aws_lambda_function.control.function_name
  principal              = "*"
  function_url_auth_type = "NONE"
}

resource "aws_lambda_permission" "url_invoke" {
  #checkov:skip=CKV_AWS_301:Public Function URL is by design; the handler enforces the session cookie
  statement_id             = "AllowInvokeViaFunctionUrl"
  action                   = "lambda:InvokeFunction"
  function_name            = aws_lambda_function.control.function_name
  principal                = "*"
  invoked_via_function_url = true
}
