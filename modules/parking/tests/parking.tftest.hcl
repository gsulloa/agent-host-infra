# Offline tests of modules/parking with mocked providers: no AWS access.
# They check the parts that make data loss structurally impossible: nobody but
# the guard role can delete a volume, IAM keeps every action behind tags, the
# table and the Recycle Bin are protected, and the triggers are wired.

mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "123456789012"
    }
  }
}

mock_provider "archive" {}

variables {
  name   = "agent-host"
  region = "us-east-1"
  volume_parking = {
    enabled              = true
    instance_id          = "i-0123456789abcdef0"
    instance_arn         = "arn:aws:ec2:us-east-1:123456789012:instance/i-0123456789abcdef0"
    availability_zone    = "us-east-1a"
    kms_key_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-2222-3333-4444-555555555555"
    root_device_name     = "/dev/sda1"
    data_device_name     = "/dev/sdg"
    root_volume_gb       = 30
    data_volume_gb       = 100
    root_volume_gb_param = "/agent-host/config/root_volume_gb"
    data_volume_gb_param = "/agent-host/config/data_volume_gb"
    root_volume_name     = "agent-host-root"
    data_volume_name     = "agent-host-data"
  }
  alerts_topic_arn = "arn:aws:sns:us-east-1:123456789012:agent-host-alerts"
}

run "defaults" {
  command = plan

  assert {
    condition     = aws_sfn_state_machine.parking.type == "STANDARD"
    error_message = "The state machine must be a Standard workflow."
  }

  assert {
    condition     = !strcontains(lower(aws_sfn_state_machine.parking.definition), "deletevolume")
    error_message = "The state machine must never reference DeleteVolume."
  }

  assert {
    condition     = jsondecode(aws_sfn_state_machine.parking.definition).StartAt == "Init" && length(regexall("\\$\\{", aws_sfn_state_machine.parking.definition)) == 0
    error_message = "The definition must start at Init and have no unrendered template variables."
  }

  assert {
    condition = (aws_lambda_function.ops.handler == "ops.handler" && aws_lambda_function.guard.handler == "guard.handler"
      && aws_lambda_function.ops.runtime == "python3.12" && aws_lambda_function.guard.runtime == "python3.12"
    && one(aws_lambda_function.ops.architectures) == "arm64" && one(aws_lambda_function.guard.architectures) == "arm64")
    error_message = "Both functions must be arm64 python3.12 with their own handler."
  }

  assert {
    condition     = aws_lambda_function.ops.reserved_concurrent_executions == 3 && aws_lambda_function.guard.reserved_concurrent_executions == 1
    error_message = "ops is capped at 3 concurrent executions and the guard at 1."
  }

  assert {
    condition = (aws_lambda_function.ops.kms_key_arn == var.volume_parking.kms_key_arn && aws_lambda_function.guard.kms_key_arn == var.volume_parking.kms_key_arn
    && aws_lambda_function.ops.environment[0].variables.TABLE_NAME == "agent-host-parking" && aws_lambda_function.guard.environment[0].variables.TABLE_NAME == "agent-host-parking")
    error_message = "The functions must use the CMK and know the table."
  }

  assert {
    condition     = aws_lambda_function.ops.environment[0].variables.ROOT_SIZE_PARAM == "/agent-host/config/root_volume_gb" && aws_lambda_function.ops.environment[0].variables.DEFAULT_INIT_RATE == "0"
    error_message = "ops reads the cycle sizes from SSM and has no default initialization rate."
  }

  # Nobody but the guard can delete volumes or snapshots.
  assert {
    condition = alltrue(flatten([
      for p in [aws_iam_role_policy.sfn.policy, aws_iam_role_policy.ops.policy, aws_iam_role_policy.events.policy] : [
        for s in jsondecode(p).Statement : [
          for a in flatten([s.Action]) : a != "ec2:DeleteVolume" && a != "ec2:DeleteSnapshot" && a != "ec2:TerminateInstances"
        ]
      ]
    ]))
    error_message = "Only the guard role may delete volumes; nobody deletes snapshots."
  }

  assert {
    condition = alltrue(flatten([
      for s in jsondecode(aws_iam_role_policy.guard.policy).Statement : [
        for a in flatten([s.Action]) : a != "ec2:DeleteSnapshot" && a != "ec2:DetachVolume" && a != "ec2:StartInstances"
      ]
    ]))
    error_message = "The guard role must not delete snapshots, detach volumes or start instances."
  }

  assert {
    condition = (
      [for s in jsondecode(aws_iam_role_policy.guard.policy).Statement : s if s.Sid == "DeleteVerifiedHostVolumes"][0].Condition.StringEquals["ec2:ResourceTag/Project"] == "agent-host"
      && [for s in jsondecode(aws_iam_role_policy.guard.policy).Statement : s if s.Sid == "DeleteVerifiedHostVolumes"][0].Condition.StringEquals["ec2:ResourceTag/AgentHostInstance"] == "i-0123456789abcdef0"
      && [for s in jsondecode(aws_iam_role_policy.guard.policy).Statement : s if s.Sid == "DeleteVerifiedHostVolumes"][0].Condition.StringEquals["ec2:AvailabilityZone"] == "us-east-1a"
      && contains(keys([for s in jsondecode(aws_iam_role_policy.guard.policy).Statement : s if s.Sid == "DeleteVerifiedHostVolumes"][0].Condition.StringEquals), "ec2:ResourceTag/AgentHostRole")
    )
    error_message = "DeleteVolume must be conditioned on the project, instance, role tags and the availability zone."
  }

  assert {
    condition = (
      [for s in jsondecode(aws_iam_role_policy.ops.policy).Statement : s if s.Sid == "CreateRootVolume"][0].Condition.NumericLessThanEquals["ec2:VolumeSize"] == 30
      && [for s in jsondecode(aws_iam_role_policy.ops.policy).Statement : s if s.Sid == "CreateDataVolume"][0].Condition.NumericLessThanEquals["ec2:VolumeSize"] == 100
      && alltrue([for sid in ["CreateRootVolume", "CreateDataVolume"] :
        [for s in jsondecode(aws_iam_role_policy.ops.policy).Statement : s if s.Sid == sid][0].Condition.Bool["ec2:Encrypted"] == "true"
        && [for s in jsondecode(aws_iam_role_policy.ops.policy).Statement : s if s.Sid == sid][0].Condition.Null["ec2:ParentSnapshot"] == "false"
        && [for s in jsondecode(aws_iam_role_policy.ops.policy).Statement : s if s.Sid == sid][0].Condition.StringEquals["ec2:AvailabilityZone"] == "us-east-1a"
      ])
    )
    error_message = "ops creates only encrypted volumes from a snapshot, in the host zone, up to the cycle sizes."
  }

  assert {
    condition     = [for s in jsondecode(aws_iam_role_policy.ops.policy).Statement : s if s.Sid == "FromVerifiedSnapshots"][0].Condition.Null["ec2:ResourceTag/AgentHostVerified"] == "false"
    error_message = "Volumes may only be created from snapshots carrying AgentHostVerified."
  }

  assert {
    condition = alltrue(flatten([
      for p in [aws_iam_role_policy.sfn.policy, aws_iam_role_policy.ops.policy, aws_iam_role_policy.guard.policy] : [
        for s in jsondecode(p).Statement : [
          for a in flatten([s.Action]) : startswith(a, "kms:") ? contains(keys(try(s.Condition.StringEquals, {})), "kms:ViaService") : true
        ]
      ]
    ]))
    error_message = "Every KMS statement must be limited with kms:ViaService."
  }

  assert {
    condition = alltrue(flatten([
      for p in [aws_iam_role_policy.sfn.policy, aws_iam_role_policy.ops.policy, aws_iam_role_policy.guard.policy] : [
        for s in jsondecode(p).Statement : contains(flatten([s.Action]), "kms:CreateGrant") ? try(s.Condition.Bool["kms:GrantIsForAWSResource"], "") == "true" : true
      ]
    ]))
    error_message = "kms:CreateGrant must require kms:GrantIsForAWSResource."
  }

  assert {
    condition = alltrue(flatten([
      for p in [aws_iam_role_policy.sfn.policy, aws_iam_role_policy.ops.policy, aws_iam_role_policy.guard.policy, aws_iam_role_policy.events.policy] : [
        for s in jsondecode(p).Statement : [
          for a in flatten([s.Action]) : a != "*" && !endswith(a, ":*")
        ]
      ]
    ]))
    error_message = "No statement may grant a wildcard action."
  }

  assert {
    condition = alltrue(flatten([
      for p in [aws_iam_role_policy.sfn.policy, aws_iam_role_policy.ops.policy, aws_iam_role_policy.guard.policy, aws_iam_role_policy.events.policy] : [
        for s in jsondecode(p).Statement : [
          for r in flatten([s.Resource]) : r != "*" || alltrue([for a in flatten([s.Action]) : startswith(a, "ec2:Describe")])
        ]
      ]
    ]))
    error_message = "Resource * is only allowed for ec2 Describe actions."
  }

  assert {
    condition     = contains(flatten([for s in jsondecode(aws_iam_role_policy.events.policy).Statement : s.Action]), "states:StartExecution") && length(jsondecode(aws_iam_role_policy.events.policy).Statement) == 1
    error_message = "The events role may only start executions."
  }

  assert {
    condition = (aws_dynamodb_table.parking.billing_mode == "PAY_PER_REQUEST" && aws_dynamodb_table.parking.deletion_protection_enabled
      && aws_dynamodb_table.parking.server_side_encryption[0].kms_key_arn == var.volume_parking.kms_key_arn
    && aws_dynamodb_table.parking.point_in_time_recovery[0].enabled && aws_dynamodb_table.parking.ttl[0].attribute_name == "expires_at")
    error_message = "The table is on-demand, encrypted with the CMK, point-in-time recoverable, protected and has a TTL."
  }

  assert {
    condition = (aws_rbin_rule.cycle_snapshots.resource_type == "EBS_SNAPSHOT" && aws_rbin_rule.cycle_snapshots.retention_period[0].retention_period_value == 7
      && aws_rbin_rule.cycle_snapshots.retention_period[0].retention_period_unit == "DAYS"
      && one(aws_rbin_rule.cycle_snapshots.resource_tags).resource_tag_key == "AgentHostParking"
    && one(aws_rbin_rule.cycle_snapshots.resource_tags).resource_tag_value == "cycle")
    error_message = "The Recycle Bin rule keeps cycle snapshots for 7 days by tag."
  }

  assert {
    condition = (aws_cloudwatch_event_rule.stopped.state == "ENABLED" && aws_cloudwatch_event_rule.reconcile.state == "ENABLED"
      && jsondecode(aws_cloudwatch_event_rule.stopped.event_pattern).detail.state == ["stopped"]
    && jsondecode(aws_cloudwatch_event_rule.stopped.event_pattern).detail["instance-id"] == ["i-0123456789abcdef0"])
    error_message = "The stopped rule watches this instance reaching stopped; both rules are enabled."
  }

  assert {
    condition     = strcontains(aws_cloudwatch_event_target.stopped.input_transformer[0].input_template, "\"action\":\"park\"") && strcontains(aws_cloudwatch_event_target.reconcile.input, "reconcile")
    error_message = "The targets must start park and reconcile executions."
  }

  assert {
    condition     = aws_cloudwatch_event_rule.reconcile.schedule_expression == "cron(0 9 * * ? *)"
    error_message = "The reconcile runs once a day by default."
  }

  # Snapshot retention (#63): one function, one role, tag-scoped deletes.
  assert {
    condition = (aws_lambda_function.retention.handler == "retention.handler" && aws_lambda_function.retention.runtime == "python3.12"
      && one(aws_lambda_function.retention.architectures) == "arm64" && aws_lambda_function.retention.reserved_concurrent_executions == 1
    && aws_lambda_function.retention.kms_key_arn == var.volume_parking.kms_key_arn)
    error_message = "The retention function is arm64 python3.12, capped at one execution and encrypted with the CMK."
  }

  assert {
    condition = (aws_lambda_function.retention.environment[0].variables.KEEP_LAST == "3" && aws_lambda_function.retention.environment[0].variables.KEEP_DAILY_DAYS == "7"
      && aws_lambda_function.retention.environment[0].variables.MAX_DELETES == "20" && aws_lambda_function.retention.environment[0].variables.RETENTION_DRY_RUN == "0"
      && aws_lambda_function.retention.environment[0].variables.INSTANCE_ID == "i-0123456789abcdef0"
    && aws_lambda_function.retention.environment[0].variables.TABLE_NAME == "agent-host-parking")
    error_message = "Retention keeps 3 and a daily one for 7 days, deletes up to 20, and is not a dry run by default."
  }

  assert {
    condition = (
      [for s in jsondecode(aws_iam_role_policy.retention.policy).Statement : s if s.Sid == "DeleteExpiredVerifiedCycleSnapshots"][0].Action == ["ec2:DeleteSnapshot"]
      && [for s in jsondecode(aws_iam_role_policy.retention.policy).Statement : s if s.Sid == "DeleteExpiredVerifiedCycleSnapshots"][0].Condition.StringEquals["ec2:ResourceTag/Project"] == "agent-host"
      && [for s in jsondecode(aws_iam_role_policy.retention.policy).Statement : s if s.Sid == "DeleteExpiredVerifiedCycleSnapshots"][0].Condition.StringEquals["ec2:ResourceTag/ManagedBy"] == "agent-host-parking"
      && [for s in jsondecode(aws_iam_role_policy.retention.policy).Statement : s if s.Sid == "DeleteExpiredVerifiedCycleSnapshots"][0].Condition.StringEquals["ec2:ResourceTag/AgentHostParking"] == "cycle"
      && [for s in jsondecode(aws_iam_role_policy.retention.policy).Statement : s if s.Sid == "DeleteExpiredVerifiedCycleSnapshots"][0].Condition.StringEquals["ec2:ResourceTag/AgentHostInstance"] == "i-0123456789abcdef0"
      && [for s in jsondecode(aws_iam_role_policy.retention.policy).Statement : s if s.Sid == "DeleteExpiredVerifiedCycleSnapshots"][0].Condition.StringEquals["ec2:ResourceTag/AgentHostRole"] == ["root", "data"]
      && [for s in jsondecode(aws_iam_role_policy.retention.policy).Statement : s if s.Sid == "DeleteExpiredVerifiedCycleSnapshots"][0].Condition.Null["ec2:ResourceTag/AgentHostVerified"] == "false"
      && [for s in jsondecode(aws_iam_role_policy.retention.policy).Statement : s if s.Sid == "DeleteExpiredVerifiedCycleSnapshots"][0].Resource == ["arn:aws:ec2:us-east-1::snapshot/*"]
    )
    error_message = "Retention may delete only verified cycle snapshots of this project and instance."
  }

  assert {
    condition = (
      [for s in jsondecode(aws_iam_role_policy.retention.policy).Statement : s if s.Sid == "NeverDeleteHeldSnapshots"][0].Effect == "Deny" && [for s in jsondecode(aws_iam_role_policy.retention.policy).Statement : s if s.Sid == "NeverDeleteHeldSnapshots"][0].Action == ["ec2:DeleteSnapshot"]
      && [for s in jsondecode(aws_iam_role_policy.retention.policy).Statement : s if s.Sid == "NeverDeleteHeldSnapshots"][0].Condition.Null["ec2:ResourceTag/AgentHostRetain"] == "false"
    )
    error_message = "A snapshot tagged AgentHostRetain can never be deleted by retention."
  }

  assert {
    condition = (
      [for s in jsondecode(aws_iam_role_policy.retention.policy).Statement : s if s.Sid == "LockAndStateItems"][0].Condition["ForAllValues:StringEquals"]["dynamodb:LeadingKeys"] == ["lock", "state"]
      && alltrue(flatten([
        for s in jsondecode(aws_iam_role_policy.retention.policy).Statement : [
          for a in flatten([s.Action]) : !contains(["ec2:DeleteVolume", "ec2:CreateSnapshot", "ec2:CreateTags", "ec2:TerminateInstances"], a) && a != "*" && !endswith(a, ":*")
        ]
      ]))
    )
    error_message = "Retention reads only the lock and state items and cannot create, tag or delete anything else."
  }

  assert {
    condition = alltrue(flatten([
      for p in [aws_iam_role_policy.sfn.policy, aws_iam_role_policy.ops.policy, aws_iam_role_policy.guard.policy, aws_iam_role_policy.events.policy] : [
        for s in jsondecode(p).Statement : !contains(flatten([s.Action]), "ec2:DeleteSnapshot")
      ]
    ]))
    error_message = "Only the retention role may delete snapshots."
  }

  assert {
    condition = (contains([for s in jsondecode(aws_iam_role_policy.sfn.policy).Statement : s if s.Sid == "InvokeParkingFunctions"][0].Resource, "arn:aws:lambda:us-east-1:123456789012:function:agent-host-parking-retention")
    && contains([for s in jsondecode(aws_iam_role_policy.sfn.policy).Statement : s if s.Sid == "InvokeParkingFunctions"][0].Resource, "arn:aws:lambda:us-east-1:123456789012:function:agent-host-parking-retention:*"))
    error_message = "The state machine may invoke the retention function."
  }

  assert {
    condition     = [for s in jsondecode(aws_iam_role_policy.ops.policy).Statement : s if s.Sid == "FromVerifiedSnapshots"][0].Condition.StringEquals["ec2:ResourceTag/AgentHostParking"] == "cycle"
    error_message = "Volumes may only be created from snapshots of the cycle."
  }

  assert {
    condition     = strcontains(aws_sfn_state_machine.parking.definition, "\"Retain\"") && strcontains(aws_sfn_state_machine.parking.definition, "\"RetainChoice\"") && !strcontains(lower(aws_sfn_state_machine.parking.definition), "deletesnapshot")
    error_message = "The state machine retains snapshots through the Lambda, never with a direct SDK delete."
  }
}

run "triggers_disabled" {
  command = plan

  variables {
    triggers_enabled = false
  }

  assert {
    condition     = aws_cloudwatch_event_rule.stopped.state == "DISABLED" && aws_cloudwatch_event_rule.reconcile.state == "DISABLED"
    error_message = "triggers_enabled = false must disable both rules."
  }
}

run "rate_validation" {
  command = plan

  variables {
    default_volume_initialization_rate_mibps = 50
  }

  expect_failures = [var.default_volume_initialization_rate_mibps]
}

run "schedule_validation" {
  command = plan

  variables {
    reconcile_schedule_expression = "every day"
  }

  expect_failures = [var.reconcile_schedule_expression]
}

run "requires_enabled_contract" {
  command = plan

  variables {
    volume_parking = {
      enabled              = false
      instance_id          = "i-0123456789abcdef0"
      instance_arn         = "arn:aws:ec2:us-east-1:123456789012:instance/i-0123456789abcdef0"
      availability_zone    = "us-east-1a"
      kms_key_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-2222-3333-4444-555555555555"
      root_device_name     = "/dev/sda1"
      data_device_name     = "/dev/sdg"
      root_volume_gb       = 30
      data_volume_gb       = 100
      root_volume_gb_param = "/agent-host/config/root_volume_gb"
      data_volume_gb_param = "/agent-host/config/data_volume_gb"
      root_volume_name     = "agent-host-root"
      data_volume_name     = "agent-host-data"
    }
  }

  expect_failures = [var.volume_parking]
}

run "retention_dry_run" {
  command = plan

  variables {
    snapshot_retention_dry_run = true
  }

  assert {
    condition     = aws_lambda_function.retention.environment[0].variables.RETENTION_DRY_RUN == "1"
    error_message = "snapshot_retention_dry_run = true must reach the function."
  }
}

run "keep_last_validation" {
  command = plan

  variables {
    snapshot_keep_last = 0
  }

  expect_failures = [var.snapshot_keep_last]
}

run "keep_daily_days_validation" {
  command = plan

  variables {
    snapshot_keep_daily_days = 36
  }

  expect_failures = [var.snapshot_keep_daily_days]
}

run "max_deletes_validation" {
  command = plan

  variables {
    snapshot_retention_max_deletes = 0
  }

  expect_failures = [var.snapshot_retention_max_deletes]
}
