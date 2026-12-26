# Volume parking 6/6 (#64): the committed prod configuration plans with the
# flag on. Mocked providers, no AWS. The real-provider proof that nothing is
# destroyed or replaced is tests/terraform/activation.bats and stopped-instance.bats.

mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
  mock_data "aws_kms_alias" {
    defaults = { target_key_arn = "arn:aws:kms:us-east-1:123456789012:key/11111111-2222-3333-4444-555555555555" }
  }
  mock_data "aws_s3_bucket" {
    defaults = { bucket = "123456789012-agent-host-artifacts" }
  }
  mock_data "aws_ssm_parameter" {
    defaults = { value = "ami-0123456789abcdef0" }
  }
  mock_data "aws_availability_zones" {
    defaults = { names = ["us-east-1a", "us-east-1b"] }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
}

mock_provider "archive" {}

variables {
  alert_email = "alerts@example.com"
}

run "committed_tfvars_activate_volume_parking" {
  command = plan

  assert {
    condition     = var.enable_volume_parking && var.data_volume_gb == 100 && var.root_volume_gb == 30
    error_message = "terraform.tfvars activates volume parking with root 30 and data 100 GiB."
  }
  assert {
    condition     = var.volume_init_usd_per_gib == 0.0036
    error_message = "The fast start price is the us-east-1 201-300 MiB/s tier."
  }
  assert {
    condition     = length(module.parking) == 1 && length(aws_ssm_parameter.parking_state_machine_arn) == 1
    error_message = "The activated plan creates the parking module and publishes its ARN for make up."
  }
  assert {
    condition     = output.volume_parking.enabled && output.volume_parking.data_volume_gb == 100 && output.volume_parking.root_volume_gb == 30
    error_message = "The contract output carries the restore sizes."
  }
  assert {
    condition     = output.data_volume_id == null
    error_message = "Terraform manages no data volume while parking."
  }
  assert {
    condition     = length(module.control_app) == 1 && length(module.remote_start) == 1
    error_message = "Every start path stays deployed and goes through the state machine."
  }
}

run "apply_two_with_triggers_off_plans" {
  command = plan

  variables {
    volume_parking_triggers_enabled = false
  }

  assert {
    condition     = length(module.parking) == 1
    error_message = "The activation apply with the triggers off still creates the module."
  }
}
