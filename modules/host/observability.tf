resource "aws_sns_topic" "alerts" {
  name              = "${var.name}-alerts"
  kms_master_key_id = var.kms_key_arn
  tags              = var.tags
}

resource "aws_sns_topic_subscription" "email" {
  count     = var.alert_email == null ? 0 : 1
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

data "aws_iam_policy_document" "alerts_topic" {
  statement {
    sid       = "AllowAccountOwner"
    actions   = ["sns:Publish", "sns:Subscribe", "sns:GetTopicAttributes"]
    resources = [aws_sns_topic.alerts.arn]

    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
  }

  statement {
    sid       = "AllowEventBridgePublish"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]

    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [aws_cloudwatch_event_rule.state_change.arn]
    }
  }

  statement {
    sid       = "AllowCloudWatchAlarmsPublish"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]

    principals {
      type        = "Service"
      identifiers = ["cloudwatch.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:cloudwatch:${var.region}:${data.aws_caller_identity.current.account_id}:alarm:${var.name}-*"]
    }
  }
}

resource "aws_sns_topic_policy" "alerts" {
  arn    = aws_sns_topic.alerts.arn
  policy = data.aws_iam_policy_document.alerts_topic.json
}

# Safety net A: the idle watcher stopped publishing heartbeats while the
# instance still reports CPU metrics. This catches a broken watcher.
resource "aws_cloudwatch_metric_alarm" "heartbeat_missing" {
  alarm_name          = "${var.name}-heartbeat-missing"
  alarm_description   = "Idle watcher heartbeat missing for 15 minutes while the instance is running"
  namespace           = "AgentHost"
  metric_name         = "Heartbeat"
  dimensions          = { InstanceId = aws_instance.host.id }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 15
  datapoints_to_alarm = 15
  threshold           = 1
  comparison_operator = "LessThanThreshold"
  treat_missing_data  = "breaching"
  tags                = var.tags
}

# Basic EC2 monitoring reports every five minutes. Require enough real CPU
# samples to span the boot grace before allowing the missing-heartbeat action.
# Missing data is not a breach, so a stopped instance cannot satisfy this gate.
resource "aws_cloudwatch_metric_alarm" "cpu_present" {
  alarm_name          = "${var.name}-cpu-presence"
  alarm_description   = "Instance has reported CPU metrics across the boot grace period"
  namespace           = "AWS/EC2"
  metric_name         = "CPUUtilization"
  dimensions          = { InstanceId = aws_instance.host.id }
  statistic           = "Average"
  period              = 300
  evaluation_periods  = ceil(var.boot_grace_minutes / 5) + 1
  datapoints_to_alarm = ceil(var.boot_grace_minutes / 5) + 1
  threshold           = -1
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  tags                = var.tags
}

resource "aws_cloudwatch_composite_alarm" "heartbeat" {
  alarm_name        = "${var.name}-heartbeat"
  alarm_description = "Stop the host when the idle watcher heartbeat is missing"

  alarm_rule = join(" AND ", [
    "ALARM(${aws_cloudwatch_metric_alarm.heartbeat_missing.alarm_name})",
    "ALARM(${aws_cloudwatch_metric_alarm.cpu_present.alarm_name})",
  ])

  alarm_actions = [aws_lambda_function.heartbeat_stop.arn, aws_sns_topic.alerts.arn]
  tags          = var.tags

  depends_on = [aws_lambda_permission.heartbeat_stop]
}

# Safety net B: low CPU for 60 minutes. Disabled by default because a running
# agent waiting on an LLM can sit near zero CPU.
resource "aws_cloudwatch_metric_alarm" "cpu_idle" {
  count = var.enable_cpu_idle_safety ? 1 : 0

  alarm_name          = "${var.name}-cpu-idle"
  alarm_description   = "CPU below 3% for 60 minutes; stop the host"
  namespace           = "AWS/EC2"
  metric_name         = "CPUUtilization"
  dimensions          = { InstanceId = aws_instance.host.id }
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 12
  datapoints_to_alarm = 12
  threshold           = 3
  comparison_operator = "LessThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = ["arn:aws:automate:${var.region}:ec2:stop", aws_sns_topic.alerts.arn]
  tags                = var.tags
}

resource "aws_cloudwatch_event_rule" "state_change" {
  name        = "${var.name}-ec2-state-change"
  description = "Publish host EC2 state changes to SNS"

  event_pattern = jsonencode({
    source      = ["aws.ec2"]
    detail-type = ["EC2 Instance State-change Notification"]
    detail = {
      instance-id = [aws_instance.host.id]
    }
  })

  tags = var.tags
}

resource "aws_cloudwatch_event_target" "state_change" {
  rule      = aws_cloudwatch_event_rule.state_change.name
  target_id = "alerts-sns"
  arn       = aws_sns_topic.alerts.arn
}

resource "aws_cloudwatch_log_group" "host" {
  #checkov:skip=CKV_AWS_338:14-day retention is an intentional cost control
  count = var.enable_cloudwatch_logs ? 1 : 0

  name              = "/agent-host/${var.name}"
  retention_in_days = 14
  kms_key_id        = var.kms_key_arn
  tags              = var.tags
}

locals {
  heartbeat_alarm_arn = "arn:aws:cloudwatch:${var.region}:${data.aws_caller_identity.current.account_id}:alarm:${var.name}-heartbeat"
}

data "archive_file" "heartbeat_stop" {
  type        = "zip"
  source_file = "${path.module}/../../lambda/stop.py"
  output_path = "${path.root}/.terraform/agent-host-stop.zip"
}

resource "aws_cloudwatch_log_group" "heartbeat_stop" {
  #checkov:skip=CKV_AWS_338:14-day retention is an intentional cost control
  name              = "/aws/lambda/${var.name}-heartbeat-stop"
  retention_in_days = 14
  kms_key_id        = var.kms_key_arn
  tags              = var.tags
}

resource "aws_iam_role" "heartbeat_stop" {
  name = "${var.name}-heartbeat-stop"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "lambda.amazonaws.com" }
    }]
  })
  tags = var.tags
}

resource "aws_iam_role_policy" "heartbeat_stop" {
  name = "${var.name}-heartbeat-stop"
  role = aws_iam_role.heartbeat_stop.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["ec2:StopInstances"]
        Resource = aws_instance.host.arn
      },
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.heartbeat_stop.arn}:*"
      },
      {
        Effect   = "Allow"
        Action   = ["kms:Decrypt"]
        Resource = var.kms_key_arn
        Condition = {
          StringEquals = { "kms:ViaService" = "lambda.${var.region}.amazonaws.com" }
        }
      },
    ]
  })
}

#trivy:ignore:AVD-AWS-0066:X-Ray tracing is an intentional cost control
resource "aws_lambda_function" "heartbeat_stop" {
  #checkov:skip=CKV_AWS_50:X-Ray tracing is an intentional cost control
  #checkov:skip=CKV_AWS_116:Idempotent stop; asynchronous Lambda retries cover transient failures
  #checkov:skip=CKV_AWS_117:Control-plane-only function; no VPC or NAT is needed
  #checkov:skip=CKV_AWS_272:Internal deployment bundle without a signing infrastructure
  function_name                  = "${var.name}-heartbeat-stop"
  role                           = aws_iam_role.heartbeat_stop.arn
  runtime                        = "python3.12"
  handler                        = "stop.handler"
  architectures                  = ["arm64"]
  memory_size                    = 128
  timeout                        = 10
  reserved_concurrent_executions = 1
  kms_key_arn                    = var.kms_key_arn
  filename                       = data.archive_file.heartbeat_stop.output_path
  source_code_hash               = data.archive_file.heartbeat_stop.output_base64sha256
  environment {
    variables = {
      INSTANCE_ID = aws_instance.host.id
      ALARM_ARN   = local.heartbeat_alarm_arn
    }
  }
  tags       = var.tags
  depends_on = [aws_iam_role_policy.heartbeat_stop]
}

resource "aws_lambda_permission" "heartbeat_stop" {
  statement_id   = "AllowHeartbeatAlarm"
  action         = "lambda:InvokeFunction"
  function_name  = aws_lambda_function.heartbeat_stop.function_name
  principal      = "lambda.alarms.cloudwatch.amazonaws.com"
  source_account = data.aws_caller_identity.current.account_id
  source_arn     = local.heartbeat_alarm_arn
}

resource "aws_budgets_budget" "monthly" {
  name         = "${var.name}-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  cost_filter {
    name   = "TagKeyValue"
    values = [format("user:Project$%s", var.name)]
  }

  dynamic "notification" {
    for_each = var.alert_email == null ? [] : [var.alert_email]

    content {
      comparison_operator        = "GREATER_THAN"
      threshold                  = 80
      threshold_type             = "PERCENTAGE"
      notification_type          = "ACTUAL"
      subscriber_email_addresses = [notification.value]
    }
  }

  dynamic "notification" {
    for_each = var.alert_email == null ? [] : [var.alert_email]

    content {
      comparison_operator        = "GREATER_THAN"
      threshold                  = 100
      threshold_type             = "PERCENTAGE"
      notification_type          = "FORECASTED"
      subscriber_email_addresses = [notification.value]
    }
  }
}
