locals {
  ami_arch          = var.arch == "arm64" ? "arm64" : "amd64"
  ami_ssm_parameter = "/aws/service/canonical/ubuntu/server/24.04/stable/current/${local.ami_arch}/hvm/ebs-gp3/ami-id"
}

data "aws_ssm_parameter" "ubuntu" {
  name = local.ami_ssm_parameter
}

resource "aws_key_pair" "host" {
  count      = var.ssh_public_key == "" ? 0 : 1
  key_name   = "${var.name}-host"
  public_key = var.ssh_public_key
  tags       = var.tags
}

resource "aws_instance" "host" {
  #checkov:skip=CKV_AWS_88:Public IP is required for egress without a NAT gateway
  #checkov:skip=CKV_AWS_126:Detailed monitoring is an intentional cost control
  ami                                  = data.aws_ssm_parameter.ubuntu.value
  instance_type                        = var.instance_type
  subnet_id                            = var.subnet_id
  vpc_security_group_ids               = [var.security_group_id]
  iam_instance_profile                 = aws_iam_instance_profile.host.name
  key_name                             = one(aws_key_pair.host[*].key_name)
  associate_public_ip_address          = true
  ebs_optimized                        = true
  instance_initiated_shutdown_behavior = "stop"
  disable_api_termination              = true
  user_data = templatefile("${path.module}/../../host/cloud-init.yaml.tftpl", {
    region                = var.region
    host_name             = var.name
    ssm_prefix            = "/agent-host"
    artifacts_bucket      = var.artifacts_bucket
    bundle_parameter_name = "/agent-host/config/bundle_key"
    provision_entrypoint  = "/opt/agent-host/core/bin/agent-host-provision"
  })
  user_data_replace_on_change = false

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    instance_metadata_tags      = "enabled"
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.root_volume_gb
    encrypted             = true
    kms_key_id            = var.kms_key_arn
    delete_on_termination = true
  }

  tags = merge(var.tags, {
    Name         = "${var.name}-host"
    IdleShutdown = "enabled"
  })

  lifecycle {
    prevent_destroy = true
    # associate_public_ip_address is read from the primary ENI association,
    # which AWS releases while the instance is stopped (the normal state). The
    # provider then reads false and, since the attribute is ForceNew, plans a
    # replacement. The value only matters at launch; the subnet stays public
    # and the security group has no ingress.
    #
    # Volume parking (#58) leaves the stopped instance without root or data
    # volumes; a Step Function recreates them from snapshots. root_block_device
    # only applies at launch: once the root is detached the provider keeps a
    # stale copy or, after an import, an empty list, and encrypted/kms_key_id
    # are ForceNew. ebs_block_device is never configured here; ignoring it keeps
    # volumes attached outside Terraform from showing as drift.
    # DataState is written by the volume parking Step Function (#60).
    ignore_changes = [ami, user_data, tags["IdleShutdown"], tags["DataState"], associate_public_ip_address, root_block_device, ebs_block_device]
  }
}

# ignore_changes on root_block_device also hides edits to root_volume_gb for an
# existing root. Warn (checks never block) so a resize is done on purpose:
# ModifyVolume by hand with the flag off, or the SSM cycle parameter with it on.
check "root_volume_size_applied" {
  assert {
    condition     = var.enable_volume_parking || try(aws_instance.host.root_block_device[0].volume_size == var.root_volume_gb, true)
    error_message = "root_volume_gb differs from the root volume in the state; Terraform ignores root_block_device changes, resize the existing root with aws ec2 modify-volume (modules/host/README.md)."
  }
}
