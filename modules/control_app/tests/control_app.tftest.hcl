# Offline tests of modules/control_app with mocked providers (#61): with the
# parking flag off nothing changes; with it on the role only starts and lists
# restore executions of the state machine and the Lambda learns its ARN.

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
}

mock_provider "archive" {}

variables {
  name                = "agent-host"
  region              = "us-east-1"
  instance_id         = "i-0123456789abcdef0"
  instance_arn        = "arn:aws:ec2:us-east-1:123456789012:instance/i-0123456789abcdef0"
  kms_key_arn         = "arn:aws:kms:us-east-1:123456789012:key/11111111-2222-3333-4444-555555555555"
  alerts_topic_arn    = "arn:aws:sns:us-east-1:123456789012:agent-host-alerts"
  instance_hourly_usd = 0.082
  ebs_gb              = 60
  max_uptime_hours    = 12
}

run "flag_off_changes_nothing" {
  command = plan

  assert {
    condition     = length(aws_iam_role_policy.parking) == 0
    error_message = "the parking policy must not exist with the flag off"
  }

  assert {
    condition     = length(keys(aws_lambda_function.control.environment[0].variables)) == 14 && !contains(keys(aws_lambda_function.control.environment[0].variables), "PARKING_STATE_MACHINE_ARN")
    error_message = "the Lambda environment must be unchanged with the flag off"
  }
}

run "flag_on_uses_the_state_machine" {
  command = plan

  variables {
    volume_parking_enabled    = true
    parking_state_machine_arn = "arn:aws:states:us-east-1:123456789012:stateMachine:agent-host-parking"
  }

  assert {
    condition     = length(aws_iam_role_policy.parking) == 1
    error_message = "the parking policy must exist with the flag on"
  }

  assert {
    condition     = length(jsondecode(aws_iam_role_policy.parking[0].policy).Statement) == 1
    error_message = "the parking policy must have a single statement"
  }

  assert {
    condition     = join(",", sort(jsondecode(aws_iam_role_policy.parking[0].policy).Statement[0].Action)) == "states:ListExecutions,states:StartExecution"
    error_message = "only ListExecutions and StartExecution are allowed"
  }

  assert {
    condition     = jsondecode(aws_iam_role_policy.parking[0].policy).Statement[0].Resource == var.parking_state_machine_arn
    error_message = "the policy must be scoped to the state machine"
  }

  assert {
    condition     = !anytrue([for a in jsondecode(aws_iam_role_policy.parking[0].policy).Statement[0].Action : startswith(a, "ec2:") || endswith(a, "*")])
    error_message = "no EC2 or wildcard actions"
  }

  assert {
    condition     = aws_lambda_function.control.environment[0].variables["PARKING_STATE_MACHINE_ARN"] == var.parking_state_machine_arn
    error_message = "the Lambda must receive the state machine ARN"
  }

  assert {
    condition     = length(keys(aws_lambda_function.control.environment[0].variables)) == 15
    error_message = "only the ARN is added to the environment"
  }
}

run "enabled_requires_the_arn" {
  command = plan

  variables {
    volume_parking_enabled = true
  }

  expect_failures = [var.volume_parking_enabled]
}

run "arn_must_be_a_state_machine" {
  command = plan

  variables {
    parking_state_machine_arn = "arn:aws:states:us-east-1:123456789012:execution:agent-host-parking:x"
  }

  expect_failures = [var.parking_state_machine_arn]
}
