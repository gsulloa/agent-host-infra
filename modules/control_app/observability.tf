resource "aws_cloudwatch_log_metric_filter" "auth_failed" {
  name           = "${var.name}-control-auth-failed"
  log_group_name = aws_cloudwatch_log_group.control.name
  pattern        = "{ $.event = \"auth_failed\" }"

  metric_transformation {
    name      = "ControlAuthFailures"
    namespace = "AgentHost"
    value     = "1"
  }
}

resource "aws_cloudwatch_metric_alarm" "auth_failed" {
  alarm_name          = "${var.name}-control-auth-failed"
  alarm_description   = "Ten or more failed control app logins in 5 minutes."
  namespace           = "AgentHost"
  metric_name         = "ControlAuthFailures"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 10
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [var.alerts_topic_arn]
  tags                = var.tags
}
