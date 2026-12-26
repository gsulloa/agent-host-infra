# Volume parking 1/6 (#59): offline plan of the host module with mocked
# providers. No AWS credentials or network calls. Mocks cannot replay a real
# refresh; tests/terraform/stopped-instance.bats covers the stopped instance.

mock_provider "aws" {
  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    }
  }
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "123456789012"
    }
  }
  mock_data "aws_ssm_parameter" {
    defaults = {
      value = "ami-0123456789abcdef0"
    }
  }
}

mock_provider "archive" {}

variables {
  region            = "us-east-1"
  name              = "agent-host"
  runtime           = "fake"
  runtime_version   = "1.0.0"
  runtime_manifest  = { RUNTIME_NAME = "fake" }
  kms_key_arn       = "arn:aws:kms:us-east-1:123456789012:key/11111111-2222-3333-4444-555555555555"
  artifacts_bucket  = "example-artifacts"
  subnet_id         = "subnet-0123456789abcdef0"
  availability_zone = "us-east-1a"
  security_group_id = "sg-0123456789abcdef0"
}

run "flag_off_manages_data_live" {
  command = plan

  assert {
    condition     = length(aws_ebs_volume.data_live) == 1 && length(aws_volume_attachment.data_live) == 1
    error_message = "With the flag off the data volume and its attachment stay managed."
  }
  assert {
    condition     = aws_ebs_volume.data_live[0].size == 30 && aws_ebs_volume.data_live[0].encrypted && aws_ebs_volume.data_live[0].kms_key_id == var.kms_key_arn
    error_message = "The managed data volume keeps 30 GiB and the CMK."
  }
  assert {
    condition     = aws_ebs_volume.data_live[0].tags["Snapshot"] == "daily" && aws_volume_attachment.data_live[0].device_name == "/dev/sdg"
    error_message = "DLM tag and /dev/sdg are unchanged."
  }
  assert {
    condition     = aws_dlm_lifecycle_policy.daily.state == "ENABLED"
    error_message = "DLM keeps running with the flag off."
  }
  assert {
    condition     = !contains(keys(aws_ssm_parameter.config), "root_volume_gb") && !contains(keys(aws_ssm_parameter.config), "volume_parking")
    error_message = "The flag off publishes no new SSM parameters."
  }
  assert {
    condition     = aws_ssm_parameter.config["data_volume_gb"].value == "30"
    error_message = "data_volume_gb in SSM is unchanged."
  }
  assert {
    condition = (
      aws_instance.host.root_block_device[0].encrypted &&
      aws_instance.host.root_block_device[0].kms_key_id == var.kms_key_arn &&
      aws_instance.host.root_block_device[0].volume_size == 30 &&
      aws_instance.host.root_block_device[0].delete_on_termination
    )
    error_message = "The root block device still defines size, CMK and delete_on_termination at launch."
  }
  assert {
    condition     = output.volume_parking.enabled == false && output.volume_parking.data_device_name == "/dev/sdg"
    error_message = "The volume_parking output reports the flag and device."
  }
}

run "flag_on_stops_creating_the_data_volume" {
  command = plan

  variables {
    enable_volume_parking = true
    data_volume_gb        = 100
  }

  assert {
    condition     = length(aws_ebs_volume.data_live) == 0 && length(aws_volume_attachment.data_live) == 0
    error_message = "With the flag on Terraform creates no data volume or attachment."
  }
  assert {
    condition     = aws_ssm_parameter.config["root_volume_gb"].value == "30" && aws_ssm_parameter.config["data_volume_gb"].value == "100"
    error_message = "The cycle sizes are published in SSM."
  }
  assert {
    condition     = aws_ssm_parameter.config["volume_parking"].value == "enabled"
    error_message = "The flag is published in SSM."
  }
  assert {
    condition     = output.data_volume_id == null && output.volume_parking.enabled
    error_message = "data_volume_id is null while parking."
  }
  assert {
    condition     = aws_instance.host.root_block_device[0].encrypted && aws_instance.host.root_block_device[0].kms_key_id == var.kms_key_arn
    error_message = "A fresh launch still encrypts the root with the CMK."
  }
  assert {
    condition     = aws_dlm_lifecycle_policy.daily.state == "DISABLED"
    error_message = "DLM is disabled while volume parking is on (#63)."
  }
}

run "root_volume_gb_must_be_a_whole_number_of_at_least_8" {
  command = plan

  variables {
    root_volume_gb = 4
  }

  expect_failures = [var.root_volume_gb]
}
