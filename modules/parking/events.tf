# A stopped host parks its volumes; a daily reconcile repairs lost events.
resource "aws_cloudwatch_event_rule" "stopped" {
  name        = "${var.name}-parking-stopped"
  description = "Park the host volumes when the instance reaches stopped"
  state       = var.triggers_enabled ? "ENABLED" : "DISABLED"
  tags        = var.tags

  event_pattern = jsonencode({
    source      = ["aws.ec2"]
    detail-type = ["EC2 Instance State-change Notification"]
    detail = {
      instance-id = [local.vp.instance_id]
      state       = ["stopped"]
    }
  })
}

resource "aws_cloudwatch_event_target" "stopped" {
  rule     = aws_cloudwatch_event_rule.stopped.name
  arn      = aws_sfn_state_machine.parking.arn
  role_arn = aws_iam_role.events.arn

  input_transformer {
    input_paths = {
      id   = "$.id"
      time = "$.time"
    }
    input_template = "{\"action\":\"park\",\"trigger\":\"ec2-stopped\",\"mode\":\"park\",\"event_id\":<id>,\"event_time\":<time>}"
  }

  retry_policy {
    maximum_event_age_in_seconds = 3600
    maximum_retry_attempts       = 20
  }
}

resource "aws_cloudwatch_event_rule" "reconcile" {
  name                = "${var.name}-parking-reconcile"
  description         = "Daily check that repairs a lost or half-finished parking cycle"
  schedule_expression = var.reconcile_schedule_expression
  state               = var.triggers_enabled ? "ENABLED" : "DISABLED"
  tags                = var.tags
}

resource "aws_cloudwatch_event_target" "reconcile" {
  rule     = aws_cloudwatch_event_rule.reconcile.name
  arn      = aws_sfn_state_machine.parking.arn
  role_arn = aws_iam_role.events.arn
  input = jsonencode({
    action  = "reconcile"
    trigger = "schedule"
  })
}
