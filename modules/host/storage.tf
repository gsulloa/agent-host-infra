locals {
  # Device names shared with the volume parking Step Function (#60): the root
  # of the Ubuntu AMI and the persistent data volume.
  root_device_name = "/dev/sda1"
  data_device_name = "/dev/sdg"
}

data "aws_iam_policy_document" "dlm_assume_role" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["dlm.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "dlm" {
  name               = "${var.name}-dlm"
  assume_role_policy = data.aws_iam_policy_document.dlm_assume_role.json
  tags               = var.tags
}

data "aws_iam_policy_document" "dlm" {
  statement {
    #checkov:skip=CKV_AWS_111:DLM snapshot lifecycle actions require wildcard resources
    #checkov:skip=CKV_AWS_356:DLM snapshot lifecycle actions require wildcard resources
    sid = "ManageVolumeSnapshots"
    actions = [
      "ec2:CreateSnapshot",
      "ec2:CreateSnapshots",
      "ec2:DeleteSnapshot",
      "ec2:DescribeInstances",
      "ec2:DescribeSnapshots",
      "ec2:DescribeVolumes",
      "ec2:DescribeSnapshotAttribute",
      "ec2:CreateTags",
      "ec2:DeleteTags",
    ]
    resources = ["*"]
  }

  statement {
    sid = "UseAgentHostKey"
    actions = [
      "kms:Decrypt",
      "kms:Encrypt",
      "kms:GenerateDataKey",
      "kms:CreateGrant",
      "kms:DescribeKey",
    ]
    resources = [var.kms_key_arn]
  }
}

resource "aws_iam_role_policy" "dlm" {
  name   = "${var.name}-dlm"
  role   = aws_iam_role.dlm.id
  policy = data.aws_iam_policy_document.dlm.json
}

# Persistent data volume of a deployment with live volumes
# (enable_volume_parking = false), mounted at /home/agent (label
# agent-host-data) on /dev/sdg. With volume parking the Step Function owns the
# data volume (modules/parking) and Terraform creates none (count 0).
# Activating a deployment that still manages this volume needs Terraform to
# forget it first (docs/volume-parking-activation.md).
resource "aws_ebs_volume" "data_live" {
  count = var.enable_volume_parking ? 0 : 1

  availability_zone = var.availability_zone
  size              = var.data_volume_gb
  type              = "gp3"
  encrypted         = true
  kms_key_id        = var.kms_key_arn

  tags = merge(var.tags, {
    Name     = "${var.name}-data"
    Snapshot = "daily"
  })

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_volume_attachment" "data_live" {
  count = var.enable_volume_parking ? 0 : 1

  device_name = local.data_device_name
  volume_id   = aws_ebs_volume.data_live[0].id
  instance_id = aws_instance.host.id

  # Turning enable_volume_parking on while this volume is still managed must
  # fail instead of detaching the live data volume.
  lifecycle {
    prevent_destroy = true
  }
}

# The managed data volume of #53 (data_v2) and its attachment, from before
# volume parking was activated in prod (#64). Forget both without destroying
# or detaching: the volume keeps serving /home/agent until the first park,
# which snapshots, verifies and deletes it (modules/parking).
removed {
  from = aws_ebs_volume.data_v2

  lifecycle {
    destroy = false
  }
}

removed {
  from = aws_volume_attachment.data_v2

  lifecycle {
    destroy = false
  }
}

# The original 100 GiB data volume and its attachment (#53). Forget them
# without destroying or detaching: a human copies the data, validates the new
# volume and deletes the old one manually (docs/operations.md).
removed {
  from = aws_ebs_volume.data

  lifecycle {
    destroy = false
  }
}

removed {
  from = aws_volume_attachment.data

  lifecycle {
    destroy = false
  }
}

resource "aws_dlm_lifecycle_policy" "daily" {
  description        = "Daily encrypted snapshots of the agent host data volume"
  execution_role_arn = aws_iam_role.dlm.arn
  # Volume parking snapshots and retains the volumes itself (#63); disabling
  # keeps every snapshot DLM already took and never rotates them.
  state = var.enable_volume_parking ? "DISABLED" : "ENABLED"

  policy_details {
    resource_types = ["VOLUME"]

    target_tags = {
      Snapshot = "daily"
    }

    schedule {
      name = "daily-snapshot"

      create_rule {
        interval      = 24
        interval_unit = "HOURS"
        times         = ["03:00"]
      }

      retain_rule {
        count = 7
      }

      copy_tags = true
    }
  }

  tags = var.tags
}
