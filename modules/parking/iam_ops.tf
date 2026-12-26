# Role of the ops Lambda: decisions, polls, state and the lock. It restores
# volumes only from verified snapshots and has no delete permission.
resource "aws_iam_role" "ops" {
  name = "${var.name}-parking-ops"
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

resource "aws_iam_role_policy" "ops" {
  #checkov:skip=CKV_AWS_355:Describe calls do not support resource-level permissions; every other statement is scoped
  #checkov:skip=CKV_AWS_290:Write access is limited by resource ARN, tag and request conditions on each statement
  #checkov:skip=CKV2_AWS_40:No full IAM privileges are granted
  name = "${var.name}-parking-ops"
  role = aws_iam_role.ops.id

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
        Sid      = "DataStateTagOnly"
        Effect   = "Allow"
        Action   = ["ec2:CreateTags"]
        Resource = [local.vp.instance_arn]
        Condition = {
          "ForAllValues:StringEquals" = { "aws:TagKeys" = ["DataState"] }
          StringLike                  = { "aws:RequestTag/DataState" = "v=1 *" }
        }
      },
      {
        Sid      = "CreateRootVolume"
        Effect   = "Allow"
        Action   = ["ec2:CreateVolume"]
        Resource = [local.volume_arns]
        Condition = {
          StringEquals = merge(local.request_tag_match, {
            "aws:RequestTag/AgentHostRole" = "root"
            "ec2:AvailabilityZone"         = local.vp.availability_zone
            "ec2:VolumeType"               = "gp3"
          })
          NumericLessThanEquals       = { "ec2:VolumeSize" = local.vp.root_volume_gb }
          Bool                        = { "ec2:Encrypted" = "true" }
          Null                        = { "ec2:ParentSnapshot" = "false" }
          "ForAllValues:StringEquals" = { "aws:TagKeys" = local.volume_tag_keys }
        }
      },
      {
        Sid      = "CreateDataVolume"
        Effect   = "Allow"
        Action   = ["ec2:CreateVolume"]
        Resource = [local.volume_arns]
        Condition = {
          StringEquals = merge(local.request_tag_match, {
            "aws:RequestTag/AgentHostRole" = "data"
            "ec2:AvailabilityZone"         = local.vp.availability_zone
            "ec2:VolumeType"               = "gp3"
          })
          NumericLessThanEquals       = { "ec2:VolumeSize" = local.vp.data_volume_gb }
          Bool                        = { "ec2:Encrypted" = "true" }
          Null                        = { "ec2:ParentSnapshot" = "false" }
          "ForAllValues:StringEquals" = { "aws:TagKeys" = local.volume_tag_keys }
        }
      },
      {
        Sid      = "FromVerifiedSnapshots"
        Effect   = "Allow"
        Action   = ["ec2:CreateVolume"]
        Resource = [local.snapshot_arns]
        Condition = {
          StringEquals = merge(local.resource_tag_match, { "ec2:ResourceTag/AgentHostParking" = "cycle" })
          Null         = { "ec2:ResourceTag/AgentHostVerified" = "false" }
        }
      },
      {
        Sid      = "TagVolumesOnCreate"
        Effect   = "Allow"
        Action   = ["ec2:CreateTags"]
        Resource = [local.volume_arns]
        Condition = {
          StringEquals = { "ec2:CreateAction" = "CreateVolume" }
        }
      },
      {
        Sid      = "EbsGrantViaEc2"
        Effect   = "Allow"
        Action   = ["kms:CreateGrant"]
        Resource = [local.vp.kms_key_arn]
        Condition = {
          StringEquals = { "kms:ViaService" = "ec2.${var.region}.amazonaws.com" }
          Bool         = { "kms:GrantIsForAWSResource" = "true" }
        }
      },
      {
        Sid      = "EbsKeyViaEc2"
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:GenerateDataKeyWithoutPlaintext", "kms:ReEncryptFrom", "kms:ReEncryptTo", "kms:DescribeKey"]
        Resource = [local.vp.kms_key_arn]
        Condition = {
          StringEquals = { "kms:ViaService" = "ec2.${var.region}.amazonaws.com" }
        }
      },
      {
        Sid      = "ParkingTable"
        Effect   = "Allow"
        Action   = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:DeleteItem", "dynamodb:Query"]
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
        Sid    = "ReadCycleParameters"
        Effect = "Allow"
        Action = ["ssm:GetParameter", "ssm:GetParameters"]
        Resource = [
          "${local.param_arn_prefix}${local.vp.root_volume_gb_param}",
          "${local.param_arn_prefix}${local.vp.data_volume_gb_param}",
          "${local.param_arn_prefix}${local.enabled_param}",
        ]
      },
      {
        Sid      = "DescribeOwnExecutions"
        Effect   = "Allow"
        Action   = ["states:DescribeExecution"]
        Resource = [local.sm_execution_arns]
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
        Resource = [local.ops_log_arn]
      },
    ]
  })
}
