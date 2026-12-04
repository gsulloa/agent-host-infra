#trivy:ignore:AVD-AWS-0136:AWS-managed SNS key avoids coupling the CMK policy to SNS
resource "aws_sns_topic" "alerts" {
  name              = "${var.name}-alerts"
  kms_master_key_id = "alias/aws/sns"
  tags              = var.tags
}

resource "aws_sns_topic_subscription" "email" {
  count     = var.alert_email == null ? 0 : 1
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

data "aws_iam_policy_document" "sns_events" {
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
      variable = "aws:SourceArn"
      values   = [aws_cloudwatch_event_rule.state_change.arn]
    }
  }
}

resource "aws_sns_topic_policy" "alerts" {
  arn    = aws_sns_topic.alerts.arn
  policy = data.aws_iam_policy_document.sns_events.json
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

# CPU presence: ALARM while the instance is running (CPU >= 0 > -1); missing
# data is not a breach, so a stopped instance does not trigger the composite.
resource "aws_cloudwatch_metric_alarm" "cpu_present" {
  alarm_name          = "${var.name}-cpu-presence"
  alarm_description   = "Instance is running and reporting CPU metrics"
  namespace           = "AWS/EC2"
  metric_name         = "CPUUtilization"
  dimensions          = { InstanceId = aws_instance.host.id }
  statistic           = "Average"
  period              = 60
  evaluation_periods  = 1
  datapoints_to_alarm = 1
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

  alarm_actions = ["arn:aws:automate:${var.region}:ec2:stop"]
  tags          = var.tags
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
  alarm_actions       = ["arn:aws:automate:${var.region}:ec2:stop"]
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
  kms_key_id        = "alias/aws/logs"
  tags              = var.tags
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
