resource "aws_iam_role" "events" {
  name = "${var.name}-parking-events"
  tags = var.tags

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "events.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = {
        StringEquals = { "aws:SourceAccount" = local.account_id }
        ArnEquals    = { "aws:SourceArn" = [local.stopped_rule_arn, local.reconcile_rule_arn] }
      }
    }]
  })
}

resource "aws_iam_role_policy" "events" {
  name = "${var.name}-parking-events"
  role = aws_iam_role.events.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid      = "StartParkingExecutions"
      Effect   = "Allow"
      Action   = ["states:StartExecution"]
      Resource = [local.sm_arn]
    }]
  })
}
