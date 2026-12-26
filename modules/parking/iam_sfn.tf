# Role of the Step Function: direct EC2 calls for detach/snapshot/attach/start
# on this host's tagged volumes only. It has no delete permission of any kind.
resource "aws_iam_role" "sfn" {
  name = "${var.name}-parking-sfn"
  tags = var.tags

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "states.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = {
        StringEquals = { "aws:SourceAccount" = local.account_id }
        ArnLike      = { "aws:SourceArn" = local.sm_arn }
      }
    }]
  })
}

resource "aws_iam_role_policy" "sfn" {
  name = "${var.name}-parking-sfn"
  role = aws_iam_role.sfn.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "InvokeParkingFunctions"
        Effect   = "Allow"
        Action   = ["lambda:InvokeFunction"]
        Resource = [local.ops_function_arn, "${local.ops_function_arn}:*", local.guard_function_arn, "${local.guard_function_arn}:*", local.retention_function_arn, "${local.retention_function_arn}:*"]
      },
      {
        Sid      = "DetachAttachHostInstance"
        Effect   = "Allow"
        Action   = ["ec2:DetachVolume", "ec2:AttachVolume"]
        Resource = [local.vp.instance_arn]
      },
      {
        Sid      = "DetachAttachHostVolumes"
        Effect   = "Allow"
        Action   = ["ec2:DetachVolume", "ec2:AttachVolume"]
        Resource = [local.volume_arns]
        Condition = {
          StringEquals = merge(local.resource_tag_match, { "ec2:AvailabilityZone" = local.vp.availability_zone })
        }
      },
      {
        Sid      = "SnapshotHostVolumes"
        Effect   = "Allow"
        Action   = ["ec2:CreateSnapshot"]
        Resource = [local.volume_arns]
        Condition = {
          StringEquals = local.resource_tag_match
        }
      },
      {
        Sid      = "CreateTaggedSnapshots"
        Effect   = "Allow"
        Action   = ["ec2:CreateSnapshot"]
        Resource = [local.snapshot_arns]
        Condition = {
          StringEquals = merge(local.request_tag_match, {
            "aws:RequestTag/AgentHostParking" = "cycle"
            "aws:RequestTag/AgentHostRole"    = ["root", "data"]
          })
          "ForAllValues:StringEquals" = { "aws:TagKeys" = local.snapshot_tag_keys }
        }
      },
      {
        Sid      = "TagSnapshotsOnCreate"
        Effect   = "Allow"
        Action   = ["ec2:CreateTags"]
        Resource = [local.snapshot_arns]
        Condition = {
          StringEquals = { "ec2:CreateAction" = "CreateSnapshot" }
        }
      },
      {
        Sid      = "StartHost"
        Effect   = "Allow"
        Action   = ["ec2:StartInstances"]
        Resource = [local.vp.instance_arn]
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
        Sid      = "PublishAlerts"
        Effect   = "Allow"
        Action   = ["sns:Publish"]
        Resource = [var.alerts_topic_arn]
      },
      {
        Sid      = "AlertsKeyViaSns"
        Effect   = "Allow"
        Action   = ["kms:GenerateDataKey", "kms:Decrypt"]
        Resource = [local.vp.kms_key_arn]
        Condition = {
          StringEquals = { "kms:ViaService" = "sns.${var.region}.amazonaws.com" }
        }
      },
    ]
  })
}
