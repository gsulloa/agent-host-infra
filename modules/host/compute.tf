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
    ignore_changes = [ami, user_data, tags["IdleShutdown"], associate_public_ip_address]
  }
}
