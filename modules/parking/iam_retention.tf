# Role of the retention Lambda (#63). This is the ONLY place in the repository,
# besides the DLM role in modules/host, that grants ec2:DeleteSnapshot
# (tests/static/volume-parking-sfn.bats enforces it). It can delete only
# verified snapshots of this host's cycle and never one tagged AgentHostRetain.
resource "aws_iam_role" "retention" {
  name = local.retention_name
  tags = var.tags

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "retention" {
  #checkov:skip=CKV_AWS_355:Describe calls do not support resource-level permissions; every other statement is scoped
  #checkov:skip=CKV_AWS_290:Write access is limited by resource ARN and tag conditions on each statement
  #checkov:skip=CKV2_AWS_40:No full IAM privileges are granted
  name = local.retention_name
  role = aws_iam_role.retention.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "DescribeSnapshotsAndVolumes"
        Effect   = "Allow"
        Action   = ["ec2:DescribeSnapshots", "ec2:DescribeVolumes"]
        Resource = "*"
      },
      {
        Sid      = "DeleteExpiredVerifiedCycleSnapshots"
        Effect   = "Allow"
        Action   = ["ec2:DeleteSnapshot"]
        Resource = [local.snapshot_arns]
        Condition = {
          StringEquals = {
            "ec2:ResourceTag/Project"           = var.name
            "ec2:ResourceTag/ManagedBy"         = "agent-host-parking"
            "ec2:ResourceTag/AgentHostParking"  = "cycle"
            "ec2:ResourceTag/AgentHostInstance" = local.vp.instance_id
            "ec2:ResourceTag/AgentHostRole"     = ["root", "data"]
          }
          Null = { "ec2:ResourceTag/AgentHostVerified" = "false" }
        }
      },
      {
        Sid       = "NeverDeleteHeldSnapshots"
        Effect    = "Deny"
        Action    = ["ec2:DeleteSnapshot"]
        Resource  = [local.snapshot_arns]
        Condition = { Null = { "ec2:ResourceTag/AgentHostRetain" = "false" } }
      },
      {
        Sid      = "LockAndStateItems"
        Effect   = "Allow"
        Action   = ["dynamodb:GetItem", "dynamodb:UpdateItem"]
        Resource = [local.table_arn]
        Condition = {
          "ForAllValues:StringEquals" = { "dynamodb:LeadingKeys" = ["lock", "state"] }
        }
      },
      {
        Sid      = "TableKeyViaDynamoDb"
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey", "kms:DescribeKey"]
        Resource = [local.vp.kms_key_arn]
        Condition = {
          StringEquals = { "kms:ViaService" = "dynamodb.${var.region}.amazonaws.com" }
        }
      },
      {
        Sid      = "DecryptEnvironment"
        Effect   = "Allow"
        Action   = ["kms:Decrypt"]
        Resource = [local.vp.kms_key_arn]
        Condition = {
          StringEquals = { "kms:ViaService" = "lambda.${var.region}.amazonaws.com" }
        }
      },
      {
        Sid      = "Logs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = [local.retention_log_arn]
      },
    ]
  })
}
