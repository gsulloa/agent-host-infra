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
    parking_table_name        = "agent-host-parking"
    parking_table_arn         = "arn:aws:dynamodb:us-east-1:123456789012:table/agent-host-parking"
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
    condition     = length(keys(aws_lambda_function.control.environment[0].variables)) == 23
    error_message = "the ARN and the eight UX keys are added to the environment"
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

# --- volume parking UX (#62) ---------------------------------------------------------

run "flag_off_has_no_parking_ux" {
  command = plan

  assert {
    condition     = length(aws_iam_role_policy.parking_ux) == 0 && length(aws_iam_role.scheduler) == 0 && length(aws_iam_role_policy.scheduler) == 0 && length(aws_scheduler_schedule_group.parking) == 0
    error_message = "no scheduler or UX resource may exist with the flag off"
  }

  assert {
    condition     = length(keys(aws_lambda_function.control.environment[0].variables)) == 14
    error_message = "the environment must keep exactly its 14 keys with the flag off"
  }
}

run "flag_on_parking_ux_is_scoped" {
  command = plan

  variables {
    volume_parking_enabled    = true
    parking_state_machine_arn = "arn:aws:states:us-east-1:123456789012:stateMachine:agent-host-parking"
    parking_table_name        = "agent-host-parking"
    parking_table_arn         = "arn:aws:dynamodb:us-east-1:123456789012:table/agent-host-parking"
  }

  assert {
    condition     = length(jsondecode(aws_iam_role_policy.parking_ux[0].policy).Statement) == 5
    error_message = "the UX policy must have exactly five statements"
  }

  assert {
    condition     = join(",", sort(flatten([for s in jsondecode(aws_iam_role_policy.parking_ux[0].policy).Statement : s.Action]))) == "dynamodb:GetItem,dynamodb:Query,ec2:DescribeSnapshots,iam:PassRole,kms:Decrypt,scheduler:CreateSchedule,scheduler:DeleteSchedule,scheduler:GetSchedule"
    error_message = "the UX policy may only grant the documented actions"
  }

  assert {
    condition     = !anytrue(flatten([for s in jsondecode(aws_iam_role_policy.parking_ux[0].policy).Statement : [for a in s.Action : endswith(a, "*")]]))
    error_message = "no wildcard actions"
  }

  assert {
    condition     = jsondecode(aws_iam_role_policy.parking_ux[0].policy).Statement[0].Resource == var.parking_table_arn
    error_message = "DynamoDB access must be scoped to the parking table"
  }

  assert {
    condition     = join(",", jsondecode(aws_iam_role_policy.parking_ux[0].policy).Statement[0].Condition["ForAllValues:StringEquals"]["dynamodb:LeadingKeys"]) == "state,history#restore,history#park"
    error_message = "DynamoDB reads must be limited to the state and history partitions"
  }

  assert {
    condition     = jsondecode(aws_iam_role_policy.parking_ux[0].policy).Statement[1].Condition.StringEquals["kms:ViaService"] == "dynamodb.us-east-1.amazonaws.com"
    error_message = "kms:Decrypt must go through DynamoDB only"
  }

  assert {
    condition     = jsondecode(aws_iam_role_policy.parking_ux[0].policy).Statement[3].Resource == "arn:aws:scheduler:us-east-1:123456789012:schedule/agent-host-parking/start-*"
    error_message = "schedules must be limited to start-* in the parking group"
  }

  assert {
    condition     = jsondecode(aws_iam_role_policy.parking_ux[0].policy).Statement[4].Resource == "arn:aws:iam::123456789012:role/agent-host-parking-scheduler" && jsondecode(aws_iam_role_policy.parking_ux[0].policy).Statement[4].Condition.StringEquals["iam:PassedToService"] == "scheduler.amazonaws.com"
    error_message = "PassRole must be limited to the scheduler role and service"
  }

  assert {
    condition     = length([for s in jsondecode(aws_iam_role_policy.parking_ux[0].policy).Statement : s if s.Resource == "*"]) == 1 && jsondecode(aws_iam_role_policy.parking_ux[0].policy).Statement[2].Resource == "*"
    error_message = "only ec2:DescribeSnapshots may use Resource *"
  }
}

run "flag_on_scheduler_role_only_starts_the_machine" {
  command = plan

  variables {
    volume_parking_enabled    = true
    parking_state_machine_arn = "arn:aws:states:us-east-1:123456789012:stateMachine:agent-host-parking"
    parking_table_name        = "agent-host-parking"
    parking_table_arn         = "arn:aws:dynamodb:us-east-1:123456789012:table/agent-host-parking"
  }

  assert {
    condition     = jsondecode(aws_iam_role.scheduler[0].assume_role_policy).Statement[0].Principal.Service == "scheduler.amazonaws.com"
    error_message = "only EventBridge Scheduler may assume the role"
  }

  assert {
    condition     = jsondecode(aws_iam_role.scheduler[0].assume_role_policy).Statement[0].Condition.StringEquals["aws:SourceAccount"] == "123456789012" && jsondecode(aws_iam_role.scheduler[0].assume_role_policy).Statement[0].Condition.ArnLike["aws:SourceArn"] == "arn:aws:scheduler:us-east-1:123456789012:schedule/agent-host-parking/*"
    error_message = "the trust must be limited to this account and the parking schedule group"
  }

  assert {
    condition     = length(jsondecode(aws_iam_role_policy.scheduler[0].policy).Statement) == 1 && join(",", jsondecode(aws_iam_role_policy.scheduler[0].policy).Statement[0].Action) == "states:StartExecution"
    error_message = "the scheduler role may only start executions"
  }

  assert {
    condition     = jsondecode(aws_iam_role_policy.scheduler[0].policy).Statement[0].Resource == var.parking_state_machine_arn
    error_message = "the scheduler role must be scoped to the state machine"
  }
}

run "flag_on_environment" {
  command = plan

  variables {
    volume_parking_enabled    = true
    parking_state_machine_arn = "arn:aws:states:us-east-1:123456789012:stateMachine:agent-host-parking"
    parking_table_name        = "agent-host-parking"
    parking_table_arn         = "arn:aws:dynamodb:us-east-1:123456789012:table/agent-host-parking"
  }

  assert {
    condition     = length(setintersection(keys(aws_lambda_function.control.environment[0].variables), ["PARKING_TABLE_NAME", "SCHEDULE_GROUP", "SCHEDULER_ROLE_ARN", "SCHEDULE_MAX_DAYS", "FAST_START_RATE_MIBPS", "VOLUME_INIT_USD_PER_GIB", "SNAPSHOT_GB_MONTH_USD", "READY_EMAIL"])) == 8
    error_message = "the environment must carry the eight UX keys"
  }

  assert {
    condition     = aws_lambda_function.control.environment[0].variables["SCHEDULE_MAX_DAYS"] == "7" && aws_lambda_function.control.environment[0].variables["FAST_START_RATE_MIBPS"] == "300" && aws_lambda_function.control.environment[0].variables["VOLUME_INIT_USD_PER_GIB"] == "" && aws_lambda_function.control.environment[0].variables["READY_EMAIL"] == "0" && aws_lambda_function.control.environment[0].variables["SCHEDULE_GROUP"] == "agent-host-parking"
    error_message = "unexpected UX environment defaults"
  }
}

run "enabled_requires_the_table" {
  command = plan

  variables {
    volume_parking_enabled    = true
    parking_state_machine_arn = "arn:aws:states:us-east-1:123456789012:stateMachine:agent-host-parking"
  }

  expect_failures = [var.parking_table_arn]
}

run "schedule_max_days_range" {
  command = plan

  variables {
    schedule_max_days = 30
  }

  expect_failures = [var.schedule_max_days]
}

run "fast_rate_range" {
  command = plan

  variables {
    fast_start_rate_mibps = 50
  }

  expect_failures = [var.fast_start_rate_mibps]
}

run "table_arn_format" {
  command = plan

  variables {
    parking_table_arn = "arn:aws:s3:::x"
  }

  expect_failures = [var.parking_table_arn]
}
