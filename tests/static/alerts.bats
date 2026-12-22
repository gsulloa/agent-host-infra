#!/usr/bin/env bats
# Alerts SNS topic: CMK encryption, scoped publishers and alarm actions.
bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
}

block() { awk -v start="$1" '$0 ~ start { f = 1 } f { print } f && /^}/ { exit }' "$2"; }

@test "alerts topic uses the CMK, not the AWS-managed SNS key" {
	run ! grep -rn 'alias/aws/sns\|AVD-AWS-0136' modules envs bootstrap --include='*.tf' --exclude-dir=.terraform
	block '^resource "aws_sns_topic" "alerts"' modules/host/observability.tf \
		| grep -qE 'kms_master_key_id *= *var\.kms_key_arn'
}

@test "topic policy scopes EventBridge and CloudWatch publishers" {
	b=$(block '^data "aws_iam_policy_document" "alerts_topic"' modules/host/observability.tf)
	echo "$b" | grep -q 'AllowEventBridgePublish'
	echo "$b" | grep -q 'AllowCloudWatchAlarmsPublish'
	echo "$b" | grep -q '"cloudwatch.amazonaws.com"'
	echo "$b" | grep -q '"events.amazonaws.com"'
	[ "$(echo "$b" | grep -c 'aws:SourceArn')" -eq 2 ]
	[ "$(echo "$b" | grep -c 'aws:SourceAccount')" -eq 2 ]
	echo "$b" | grep -qF 'values   = [aws_cloudwatch_event_rule.state_change.arn]'
	echo "$b" | grep -qF 'values   = ["arn:aws:cloudwatch:${var.region}:${data.aws_caller_identity.current.account_id}:alarm:${var.name}-*"]'
	run ! grep -E 'values *= *\["\*"\]' <<<"$b"
	echo "$b" | grep -qF ':alarm:${var.name}-*'
	# No unconditioned wildcard principal.
	run ! grep -E 'identifiers *= *\["\*"\]' <<<"$b"
	grep -qF 'policy = data.aws_iam_policy_document.alerts_topic.json' modules/host/observability.tf
}

@test "key policy lets alarms and rules use the CMK via SNS, scoped, keeping existing statements" {
	b=$(block '^resource "aws_kms_key" "agent_host"' bootstrap/main.tf)
	for sid in EnableAccountIAMPermissions EncryptProjectLogs AllowCloudWatchAlarmsViaSns AllowEventBridgeRulesViaSns; do
		echo "$b" | grep -q "\"$sid\""
	done
	echo "$b" | grep -q '"cloudwatch.amazonaws.com"'
	echo "$b" | grep -q '"events.amazonaws.com"'
	echo "$b" | grep -qF ':alarm:${var.name}-*'
	[ "$(echo "$b" | grep -c '"aws:SourceAccount"')" -ge 1 ]
	cw=$(echo "$b" | awk 'index($0, "\"AllowCloudWatchAlarmsViaSns\"") { f = 1 } f { print } f && /^      },?$/ { exit }')
	echo "$cw" | grep -qF '"aws:SourceAccount" = local.account_id'
	echo "$cw" | grep -qF '"aws:SourceArn" = "arn:aws:cloudwatch:${var.region}:${local.account_id}:alarm:${var.name}-*"'
	# EventBridge: AWS does not support aws:Source* in the KMS policy for it.
	eb=$(echo "$b" | awk 'index($0, "\"AllowEventBridgeRulesViaSns\"") { f = 1 } f { print } f && /^      },?$/ { exit }')
	run ! grep -E 'aws:Source|Condition' <<<"$eb"
	# The service statements never get admin or re-encrypt actions.
	for sid in AllowCloudWatchAlarmsViaSns AllowEventBridgeRulesViaSns; do
		s=$(echo "$b" | awk -v sid="\"$sid\"" 'index($0, sid) { f = 1 } f { print } f && /^      },?$/ { exit }')
		echo "$s" | grep -qF '"kms:GenerateDataKey*"'
		run ! grep -E 'kms:\*|ReEncrypt|CreateGrant|"kms:Encrypt"' <<<"$s"
	done
	grep -q 'prevent_destroy = true' <<<"$b"
}

@test "host role can only use the CMK for alerts through SNS" {
	b=$(awk '/sid *= *"EncryptAlertsViaSns"/ { f = 1 } f { print } f && /^  }/ { exit }' modules/host/iam.tf)
	echo "$b" | grep -qF '"kms:GenerateDataKey*"'
	echo "$b" | grep -qF 'resources = [var.kms_key_arn]'
	echo "$b" | grep -qF 'variable = "kms:ViaService"'
	echo "$b" | grep -qF 'sns.${var.region}.amazonaws.com'
	run ! grep -q '"\*"' <<<"$b"
	grep -q 'sid       = "DenyDecryptControlAppSecrets"' modules/host/iam.tf
}

@test "alarms notify the topic and keep their stop actions" {
	comp=$(block '^resource "aws_cloudwatch_composite_alarm" "heartbeat"' modules/host/observability.tf)
	echo "$comp" | grep -qF 'aws_lambda_function.heartbeat_stop.arn'
	echo "$comp" | grep -qF 'aws_sns_topic.alerts.arn'
	cpu=$(block '^resource "aws_cloudwatch_metric_alarm" "cpu_idle"' modules/host/observability.tf)
	echo "$cpu" | grep -qF 'arn:aws:automate:${var.region}:ec2:stop'
	echo "$cpu" | grep -qF 'aws_sns_topic.alerts.arn'
	for comp_alarm in heartbeat_missing cpu_present; do
		run ! grep -q alarm_actions <<<"$(block "^resource \"aws_cloudwatch_metric_alarm\" \"$comp_alarm\"" modules/host/observability.tf)"
	done
}

@test "control app auth alarm notifies the alerts topic" {
	block '^resource "aws_cloudwatch_metric_alarm" "auth_failed"' modules/control_app/observability.tf \
		| grep -qE 'alarm_actions *= *\[var\.alerts_topic_arn\]'
	run ! grep -q 'No alarm_actions on purpose' modules/control_app/observability.tf
	grep -q 'variable "alerts_topic_arn"' modules/control_app/variables.tf
	block '^module "control_app"' envs/prod/main.tf \
		| grep -qE 'alerts_topic_arn *= *module\.host\.alerts_topic_arn'
}
