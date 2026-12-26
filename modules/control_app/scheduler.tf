# Scheduled one-shot starts and the read access of the volume parking UX (#62).
# Everything here exists only with volume_parking_enabled.
locals {
  schedule_group_name  = "${var.name}-parking"
  scheduler_role_name  = "${var.name}-parking-scheduler"
  account_id           = data.aws_caller_identity.current.account_id
  scheduler_role_arn   = "arn:aws:iam::${local.account_id}:role/${local.scheduler_role_name}"
  schedule_arn_prefix  = "arn:aws:scheduler:${var.region}:${local.account_id}:schedule/${local.schedule_group_name}/start-*"
  schedule_arns_in_grp = "arn:aws:scheduler:${var.region}:${local.account_id}:schedule/${local.schedule_group_name}/*"

  parking_ux_env = {
    PARKING_TABLE_NAME      = var.parking_table_name == null ? "" : var.parking_table_name
    SCHEDULE_GROUP          = local.schedule_group_name
    SCHEDULER_ROLE_ARN      = local.scheduler_role_arn
    SCHEDULE_MAX_DAYS       = tostring(var.schedule_max_days)
    FAST_START_RATE_MIBPS   = tostring(var.fast_start_rate_mibps)
    VOLUME_INIT_USD_PER_GIB = var.volume_init_usd_per_gib == null ? "" : tostring(var.volume_init_usd_per_gib)
    SNAPSHOT_GB_MONTH_USD   = tostring(var.snapshot_gb_month_usd)
    READY_EMAIL             = var.ready_email_enabled ? "1" : "0"
  }
}

# One-shot scheduled starts live in their own group so IAM can scope them (#62).
resource "aws_scheduler_schedule_group" "parking" {
  count = var.volume_parking_enabled ? 1 : 0

  name = local.schedule_group_name
  tags = var.tags
}

resource "aws_iam_role" "scheduler" {
  count = var.volume_parking_enabled ? 1 : 0

  name = local.scheduler_role_name
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "scheduler.amazonaws.com" }
      Condition = {
        StringEquals = { "aws:SourceAccount" = local.account_id }
        ArnLike      = { "aws:SourceArn" = local.schedule_arns_in_grp }
      }
    }]
  })
  tags = var.tags
}

resource "aws_iam_role_policy" "scheduler" {
  count = var.volume_parking_enabled ? 1 : 0

  name = local.scheduler_role_name
  role = aws_iam_role.scheduler[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid      = "StartRestoreExecution"
      Effect   = "Allow"
      Action   = ["states:StartExecution"]
      Resource = var.parking_state_machine_arn
    }]
  })
}

# Separate from the policies of #61 so that with the flag off no existing policy changes.
resource "aws_iam_role_policy" "parking_ux" {
  #checkov:skip=CKV_AWS_355:ec2:DescribeSnapshots has no resource-level permissions; the code filters by project tags
  #checkov:skip=CKV_AWS_290:ec2:DescribeSnapshots has no resource-level permissions; the code filters by project tags
  count = var.volume_parking_enabled ? 1 : 0

  name = "${var.name}-control-parking-ux"
  role = aws_iam_role.control.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ReadParkingStateAndHistory"
        Effect   = "Allow"
        Action   = ["dynamodb:GetItem", "dynamodb:Query"]
        Resource = var.parking_table_arn
        Condition = {
          "ForAllValues:StringEquals" = { "dynamodb:LeadingKeys" = ["state", "history#restore", "history#park"] }
        }
      },
      {
        Sid       = "ParkingTableKeyViaDynamoDb"
        Effect    = "Allow"
        Action    = ["kms:Decrypt"]
        Resource  = var.kms_key_arn
        Condition = { StringEquals = { "kms:ViaService" = "dynamodb.${var.region}.amazonaws.com" } }
      },
      {
        # DescribeSnapshots has no resource-level permissions.
        Sid      = "DescribeParkingSnapshots"
        Effect   = "Allow"
        Action   = ["ec2:DescribeSnapshots"]
        Resource = "*"
      },
      {
        Sid      = "OneShotStartSchedule"
        Effect   = "Allow"
        Action   = ["scheduler:CreateSchedule", "scheduler:GetSchedule", "scheduler:DeleteSchedule"]
        Resource = local.schedule_arn_prefix
      },
      {
        Sid       = "PassSchedulerRole"
        Effect    = "Allow"
        Action    = ["iam:PassRole"]
        Resource  = local.scheduler_role_arn
        Condition = { StringEquals = { "iam:PassedToService" = "scheduler.amazonaws.com" } }
      },
    ]
  })
}
