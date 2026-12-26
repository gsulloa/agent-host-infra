# Role of the guard Lambda. This is the ONLY place in the repository that grants
# ec2:DeleteVolume (tests/static/volume-parking-sfn.bats enforces it).
resource "aws_iam_role" "guard" {
  name = "${var.name}-parking-guard"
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

resource "aws_iam_role_policy" "guard" {
  #checkov:skip=CKV_AWS_355:Describe calls do not support resource-level permissions; every other statement is scoped
  #checkov:skip=CKV_AWS_290:Write access is limited by resource ARN and tag conditions on each statement
  #checkov:skip=CKV2_AWS_40:No full IAM privileges are granted
  name = "${var.name}-parking-guard"
  role = aws_iam_role.guard.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "DescribeEc2"
        Effect   = "Allow"
        Action   = ["ec2:DescribeInstances", "ec2:DescribeVolumes", "ec2:DescribeSnapshots"]
        Resource = "*"
      },
      {
        Sid      = "DeleteVerifiedHostVolumes"
        Effect   = "Allow"
        Action   = ["ec2:DeleteVolume"]
        Resource = [local.volume_arns]
        Condition = {
          StringEquals = merge(local.resource_tag_match, {
            "ec2:ResourceTag/AgentHostRole" = ["root", "data"]
            "ec2:AvailabilityZone"          = local.vp.availability_zone
          })
        }
      },
      {
        Sid      = "MarkVerifiedSnapshots"
        Effect   = "Allow"
        Action   = ["ec2:CreateTags"]
        Resource = [local.snapshot_arns]
        Condition = {
          StringEquals                = local.resource_tag_match
          "ForAllValues:StringEquals" = { "aws:TagKeys" = ["AgentHostVerified"] }
        }
      },
      {
        Sid      = "LockAndCycle"
        Effect   = "Allow"
        Action   = ["dynamodb:GetItem", "dynamodb:UpdateItem"]
        Resource = [local.table_arn]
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
        Resource = [local.guard_log_arn]
      },
    ]
  })
}
