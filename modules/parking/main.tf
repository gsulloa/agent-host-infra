data "aws_caller_identity" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  vp         = var.volume_parking

  sm_name           = "${var.name}-parking"
  sm_arn            = "arn:aws:states:${var.region}:${local.account_id}:stateMachine:${local.sm_name}"
  sm_execution_arns = "arn:aws:states:${var.region}:${local.account_id}:execution:${local.sm_name}:*"

  ops_name               = "${var.name}-parking-ops"
  guard_name             = "${var.name}-parking-guard"
  retention_name         = "${var.name}-parking-retention"
  ops_function_arn       = "arn:aws:lambda:${var.region}:${local.account_id}:function:${local.ops_name}"
  guard_function_arn     = "arn:aws:lambda:${var.region}:${local.account_id}:function:${local.guard_name}"
  retention_function_arn = "arn:aws:lambda:${var.region}:${local.account_id}:function:${local.retention_name}"

  table_name = "${var.name}-parking"
  table_arn  = "arn:aws:dynamodb:${var.region}:${local.account_id}:table/${local.table_name}"

  enabled_param      = "/agent-host/config/volume_parking"
  param_arn_prefix   = "arn:aws:ssm:${var.region}:${local.account_id}:parameter"
  volume_arns        = "arn:aws:ec2:${var.region}:${local.account_id}:volume/*"
  snapshot_arns      = "arn:aws:ec2:${var.region}::snapshot/*"
  stopped_rule_arn   = "arn:aws:events:${var.region}:${local.account_id}:rule/${var.name}-parking-stopped"
  reconcile_rule_arn = "arn:aws:events:${var.region}:${local.account_id}:rule/${var.name}-parking-reconcile"
  ops_log_arn        = "arn:aws:logs:${var.region}:${local.account_id}:log-group:/aws/lambda/${local.ops_name}:*"
  guard_log_arn      = "arn:aws:logs:${var.region}:${local.account_id}:log-group:/aws/lambda/${local.guard_name}:*"
  retention_log_arn  = "arn:aws:logs:${var.region}:${local.account_id}:log-group:/aws/lambda/${local.retention_name}:*"

  # Tag keys the roles may set; IAM enforces them with aws:TagKeys.
  snapshot_tag_keys = ["Name", "Project", "ManagedBy", "AgentHostInstance", "AgentHostRole", "AgentHostCycle",
  "AgentHostSourceVolume", "AgentHostStopRef", "AgentHostParking"]
  volume_tag_keys = ["Name", "Project", "ManagedBy", "AgentHostInstance", "AgentHostRole", "AgentHostCycle",
  "AgentHostSourceSnapshot"]

  # Only resources of this project and host are ever touched.
  resource_tag_match = {
    "ec2:ResourceTag/Project"           = var.name
    "ec2:ResourceTag/AgentHostInstance" = local.vp.instance_id
  }
  request_tag_match = {
    "aws:RequestTag/Project"           = var.name
    "aws:RequestTag/AgentHostInstance" = local.vp.instance_id
  }
}

# The ARNs are built from names so that the policies are known at plan time and
# the state machine, the functions and the roles do not depend on each other.
# Each resource asserts after apply that its real ARN equals the constructed one.

data "archive_file" "parking" {
  type        = "zip"
  source_dir  = "${path.module}/../../lambda/parking"
  excludes    = ["README.md", "__pycache__", "**/__pycache__/**", "**/*.pyc"]
  output_path = "${path.module}/.terraform/agent-host-parking.zip"
}

resource "aws_cloudwatch_log_group" "ops" {
  #checkov:skip=CKV_AWS_338:14-day retention is an intentional cost control
  name              = "/aws/lambda/${local.ops_name}"
  retention_in_days = 14
  kms_key_id        = var.volume_parking.kms_key_arn
  tags              = var.tags
}

resource "aws_cloudwatch_log_group" "guard" {
  #checkov:skip=CKV_AWS_338:14-day retention is an intentional cost control
  name              = "/aws/lambda/${local.guard_name}"
  retention_in_days = 14
  kms_key_id        = var.volume_parking.kms_key_arn
  tags              = var.tags
}

resource "aws_cloudwatch_log_group" "retention" {
  #checkov:skip=CKV_AWS_338:14-day retention is an intentional cost control
  name              = "/aws/lambda/${local.retention_name}"
  retention_in_days = 14
  kms_key_id        = var.volume_parking.kms_key_arn
  tags              = var.tags
}

#trivy:ignore:AVD-AWS-0066:X-Ray tracing is an intentional cost control
resource "aws_lambda_function" "ops" {
  #checkov:skip=CKV_AWS_50:X-Ray tracing is an intentional cost control
  #checkov:skip=CKV_AWS_116:Invoked synchronously by Step Functions, which retries and alerts; a DLQ does not apply
  #checkov:skip=CKV_AWS_117:The function does not need a VPC; that would require NAT or endpoints
  #checkov:skip=CKV_AWS_272:Code signing does not apply to this internal function
  function_name                  = local.ops_name
  role                           = aws_iam_role.ops.arn
  runtime                        = "python3.12"
  handler                        = "ops.handler"
  architectures                  = ["arm64"]
  memory_size                    = 256
  timeout                        = 60
  reserved_concurrent_executions = 3
  kms_key_arn                    = local.vp.kms_key_arn
  filename                       = data.archive_file.parking.output_path
  source_code_hash               = data.archive_file.parking.output_base64sha256
  tags                           = var.tags

  environment {
    variables = {
      INSTANCE_ID       = local.vp.instance_id
      PROJECT           = var.name
      KMS_KEY_ARN       = local.vp.kms_key_arn
      AVAILABILITY_ZONE = local.vp.availability_zone
      ROOT_DEVICE_NAME  = local.vp.root_device_name
      DATA_DEVICE_NAME  = local.vp.data_device_name
      ROOT_VOLUME_NAME  = local.vp.root_volume_name
      DATA_VOLUME_NAME  = local.vp.data_volume_name
      ROOT_SIZE_PARAM   = local.vp.root_volume_gb_param
      DATA_SIZE_PARAM   = local.vp.data_volume_gb_param
      ENABLED_PARAM     = local.enabled_param
      TABLE_NAME        = local.table_name
      DEFAULT_INIT_RATE = tostring(var.default_volume_initialization_rate_mibps)
    }
  }

  depends_on = [aws_cloudwatch_log_group.ops, aws_iam_role_policy.ops]

  lifecycle {
    postcondition {
      condition     = self.arn == local.ops_function_arn
      error_message = "The ops function ARN differs from the one the IAM policies and the state machine use."
    }
  }
}

#trivy:ignore:AVD-AWS-0066:X-Ray tracing is an intentional cost control
resource "aws_lambda_function" "guard" {
  #checkov:skip=CKV_AWS_50:X-Ray tracing is an intentional cost control
  #checkov:skip=CKV_AWS_116:Invoked synchronously by Step Functions, which retries and alerts; a DLQ does not apply
  #checkov:skip=CKV_AWS_117:The function does not need a VPC; that would require NAT or endpoints
  #checkov:skip=CKV_AWS_272:Code signing does not apply to this internal function
  function_name = local.guard_name
  role          = aws_iam_role.guard.arn
  runtime       = "python3.12"
  handler       = "guard.handler"
  architectures = ["arm64"]
  memory_size   = 128
  timeout       = 60
  # One delete at a time: two concurrent deletions are impossible by design.
  reserved_concurrent_executions = 1
  kms_key_arn                    = local.vp.kms_key_arn
  filename                       = data.archive_file.parking.output_path
  source_code_hash               = data.archive_file.parking.output_base64sha256
  tags                           = var.tags

  environment {
    variables = {
      INSTANCE_ID = local.vp.instance_id
      PROJECT     = var.name
      KMS_KEY_ARN = local.vp.kms_key_arn
      TABLE_NAME  = local.table_name
    }
  }

  depends_on = [aws_cloudwatch_log_group.guard, aws_iam_role_policy.guard]

  lifecycle {
    postcondition {
      condition     = self.arn == local.guard_function_arn
      error_message = "The guard function ARN differs from the one the IAM policies and the state machine use."
    }
  }
}

# The only function that deletes snapshots (#63): it runs inside the reconcile
# execution, under the lock, and only for verified cycle snapshots.
#trivy:ignore:AVD-AWS-0066:X-Ray tracing is an intentional cost control
resource "aws_lambda_function" "retention" {
  #checkov:skip=CKV_AWS_50:X-Ray tracing is an intentional cost control
  #checkov:skip=CKV_AWS_116:Invoked synchronously by Step Functions, which catches and alerts; a DLQ does not apply
  #checkov:skip=CKV_AWS_117:The function does not need a VPC; that would require NAT or endpoints
  #checkov:skip=CKV_AWS_272:Code signing does not apply to this internal function
  function_name = local.retention_name
  role          = aws_iam_role.retention.arn
  runtime       = "python3.12"
  handler       = "retention.handler"
  architectures = ["arm64"]
  memory_size   = 128
  timeout       = 120
  # One retention run at a time, like the guard.
  reserved_concurrent_executions = 1
  kms_key_arn                    = local.vp.kms_key_arn
  filename                       = data.archive_file.parking.output_path
  source_code_hash               = data.archive_file.parking.output_base64sha256
  tags                           = var.tags

  environment {
    variables = {
      INSTANCE_ID       = local.vp.instance_id
      PROJECT           = var.name
      KMS_KEY_ARN       = local.vp.kms_key_arn
      TABLE_NAME        = local.table_name
      KEEP_LAST         = tostring(var.snapshot_keep_last)
      KEEP_DAILY_DAYS   = tostring(var.snapshot_keep_daily_days)
      MAX_DELETES       = tostring(var.snapshot_retention_max_deletes)
      RETENTION_DRY_RUN = var.snapshot_retention_dry_run ? "1" : "0"
    }
  }

  depends_on = [aws_cloudwatch_log_group.retention, aws_iam_role_policy.retention]

  lifecycle {
    postcondition {
      condition     = self.arn == local.retention_function_arn
      error_message = "The retention function ARN differs from the one the IAM policies and the state machine use."
    }
  }
}

resource "aws_sfn_state_machine" "parking" {
  #checkov:skip=CKV_AWS_284:X-Ray tracing is an intentional cost control
  #checkov:skip=CKV_AWS_285:Standard execution history (90 days) and SNS alerts cover auditing; avoids logs delivery permissions on *
  name     = local.sm_name
  type     = "STANDARD"
  role_arn = aws_iam_role.sfn.arn
  tags     = var.tags

  definition = jsonencode(jsondecode(templatefile("${path.module}/state_machine.asl.json", {
    ops_function_arn       = local.ops_function_arn
    guard_function_arn     = local.guard_function_arn
    retention_function_arn = local.retention_function_arn
    alerts_topic_arn       = var.alerts_topic_arn
    instance_id            = local.vp.instance_id
  })))

  tracing_configuration {
    enabled = false
  }

  logging_configuration {
    level = "OFF"
  }

  lifecycle {
    postcondition {
      condition     = self.arn == local.sm_arn
      error_message = "The state machine ARN differs from the one the IAM trust policy uses."
    }
  }
}
