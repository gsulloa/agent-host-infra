#!/usr/bin/env bats

@test "heartbeat stop rejects unrelated events and stops only the configured instance" {
  run python3 - "$BATS_TEST_DIRNAME/../../lambda/stop.py" <<'PY'
import importlib.util
import os
import sys
from unittest.mock import Mock, patch

sdk = Mock()
sys.modules["boto3"] = sdk
spec = importlib.util.spec_from_file_location("heartbeat_stop", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
env = {"INSTANCE_ID": "i-configured", "ALARM_ARN": "arn:configured"}
with patch.dict(os.environ, env):
    for event in [
        {},
        {"source": "other", "alarmArn": "arn:configured", "alarmData": {"state": {"value": "ALARM"}}},
        {"source": "aws.cloudwatch", "alarmArn": "arn:other", "alarmData": {"state": {"value": "ALARM"}}},
        {"source": "aws.cloudwatch", "alarmArn": "arn:configured", "alarmData": {"state": {"value": "OK"}}},
    ]:
        assert module.handler(event, None) == {"stopped": False}
    sdk.client.assert_not_called()
    event = {"source": "aws.cloudwatch", "alarmArn": "arn:configured", "alarmData": {"state": {"value": "ALARM"}}}
    assert module.handler(event, None) == {"stopped": True}
    sdk.client.assert_called_once_with("ec2")
    sdk.client.return_value.stop_instances.assert_called_once_with(InstanceIds=["i-configured"])
PY
  [ "$status" -eq 0 ]
}

@test "heartbeat stop is wired as a least-privilege alarm action" {
  cd "$BATS_TEST_DIRNAME/../.."
  grep -q 'alarm_actions = \[aws_lambda_function.heartbeat_stop.arn, aws_sns_topic.alerts.arn\]' modules/host/observability.tf
  grep -q 'principal      = "lambda.alarms.cloudwatch.amazonaws.com"' modules/host/observability.tf
  grep -q 'source_arn     = local.heartbeat_alarm_arn' modules/host/observability.tf
  grep -q 'Resource = aws_instance.host.arn' modules/host/observability.tf
  ! grep -q 'automate:${var.region}:ec2:stop' <(sed -n '/resource "aws_cloudwatch_composite_alarm"/,/^}/p' modules/host/observability.tf)
}
