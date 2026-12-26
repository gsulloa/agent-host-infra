#!/usr/bin/env bats
# Volume parking 3/6 (#61): with volume parking on, no start path may call
# StartInstances: the CLI, remote start and the control app restore through the
# state machine, their IAM loses ec2:StartInstances and everything is wired
# behind enable_volume_parking. Negatives mutate a copy of the tree in
# $BATS_TEST_TMPDIR and always prove the mutation applied.

bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
	export PYTHONDONTWRITEBYTECODE=1
	TREE="$BATS_TEST_TMPDIR/tree"
}

# Copies the scanned directories (without provider caches) to $TREE.
copy_tree() {
	rm -rf "$TREE"
	mkdir -p "$TREE"
	tar -cf - --exclude=.terraform --exclude=__pycache__ bin lambda host modules envs scripts | tar -xf - -C "$TREE"
}

# Replaces the first occurrence of the literal $2 in $TREE/$1 with $3.
tree_mutate() {
	python3 -I - "$TREE/$1" "$2" "$3" <<'PY'
import sys
path, old, new = sys.argv[1:4]
text = open(path).read()
if old not in text:
    sys.exit("mutation not applied: " + old)
open(path, "w").write(text.replace(old, new, 1))
PY
}

check_tree() { python3 -I tests/static/start_paths_check.py "$TREE"; }

# Prints the top-level block whose first line starts with $2.
tf_block() {
	awk -v hdr="$2" 'index($0, hdr) == 1 { f = 1 } f { print } f && /^}/ { exit }' "$1"
}

@test "no start path calls StartInstances directly when volume parking is on" {
	run python3 -I tests/static/start_paths_check.py .
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "the inventory fails when a start path bypasses the restore state machine" {
	copy_tree
	check_tree

	copy_tree
	tree_mutate bin/agent-host 'cmd_handoff() {' 'cmd_handoff() {
	aws_cli ec2 start-instances --instance-ids "$INSTANCE_ID"'
	run ! check_tree

	copy_tree
	tree_mutate bin/agent-host 'cmd_setup() {' 'cmd_setup() {
	start_instance_direct stopped'
	run ! check_tree

	copy_tree
	tree_mutate lambda/control/app.py '        return _stop(event, ctx)' '        ops._client("ec2").start_instances(InstanceIds=[cfg["instance_id"]])
        return _stop(event, ctx)'
	run ! check_tree

	copy_tree
	tree_mutate modules/remote_start/main.tf 'for_each = var.volume_parking_enabled ? [] : [1]' 'for_each = [1]'
	run ! check_tree

	copy_tree
	tree_mutate modules/control_app/iam.tf '? ["ec2:StopInstances"] :' '? ["ec2:StartInstances", "ec2:StopInstances"] :'
	run ! check_tree

	copy_tree
	printf '\naws ec2 start-instances --instance-ids "$1"\n' >>"$TREE/host/core/bin/agent-host-remote"
	run ! check_tree

	copy_tree
	tree_mutate lambda/start.py '    if arn:
        try:' '    _start_direct(boto3.client("ec2", region_name=REGION))
    if arn:
        try:'
	run ! check_tree
}

@test "start paths use a fixed restore input" {
	grep -qF "RESTORE_INPUT='{\"action\":\"restore\",\"requested_by\":\"cli\"}'" bin/agent-host
	grep -q '"requested_by": "remote_start"' lambda/start.py
	grep -q '"requested_by": "control_app"' lambda/control/ops.py
	run ! grep -nE 'start_execution\([^)]*input=(event|body|_parse_body)' lambda/start.py lambda/control/*.py
}

@test "restore IAM is scoped to the parking state machine" {
	local f block
	for f in modules/remote_start/main.tf modules/control_app/iam.tf; do
		block=$(tf_block "$f" 'resource "aws_iam_role_policy" "parking" {')
		[ -n "$block" ]
		grep -qF 'count = var.volume_parking_enabled ? 1 : 0' <<<"$block"
		grep -qF '"states:ListExecutions", "states:StartExecution"' <<<"$block"
		grep -qF 'Resource = var.parking_state_machine_arn' <<<"$block"
		run ! grep -E 'states:\*|"\*"|DescribeExecution|StopExecution|ec2:' <<<"$block"
	done
	copy_tree
	tree_mutate modules/control_app/iam.tf 'Resource = var.parking_state_machine_arn' 'Resource = "*"'
	block=$(tf_block "$TREE/modules/control_app/iam.tf" 'resource "aws_iam_role_policy" "parking" {')
	run ! grep -qF 'Resource = var.parking_state_machine_arn' <<<"$block"
	# CreateGrant is only needed to start encrypted volumes directly.
	block=$(awk '/dynamic "statement" \{/ { f = 1 } f { print } f && /^  \}$/ { exit }' modules/control_app/iam.tf)
	grep -qF 'for_each = var.volume_parking_enabled ? [] : [1]' <<<"$block"
	grep -qF 'kms:CreateGrant' <<<"$block"
}

@test "flag off keeps the Lambda environments unchanged" {
	local f
	for f in modules/remote_start/main.tf modules/control_app/main.tf; do
		grep -qF 'var.volume_parking_enabled ? { PARKING_STATE_MACHINE_ARN = var.parking_state_machine_arn } : {},' "$f"
		grep -qF 'variables = merge(' "$f"
	done
	copy_tree
	tree_mutate modules/remote_start/main.tf 'var.volume_parking_enabled ? { PARKING_STATE_MACHINE_ARN = var.parking_state_machine_arn } : {},' '{ PARKING_STATE_MACHINE_ARN = var.parking_state_machine_arn },'
	run ! grep -qF 'var.volume_parking_enabled ? { PARKING_STATE_MACHINE_ARN' "$TREE/modules/remote_start/main.tf"
}

@test "prod wires the restore paths behind enable_volume_parking" {
	local m block
	for m in remote_start control_app; do
		block=$(tf_block envs/prod/main.tf "module \"$m\" {")
		grep -qF 'volume_parking_enabled    = var.enable_volume_parking' <<<"$block"
		grep -qF 'parking_state_machine_arn = one(module.parking[*].state_machine_arn)' <<<"$block"
	done
	block=$(tf_block envs/prod/main.tf 'resource "aws_ssm_parameter" "parking_state_machine_arn" {')
	grep -qF 'count = var.enable_volume_parking ? 1 : 0' <<<"$block"
	grep -qF 'name  = "/agent-host/config/parking_state_machine_arn"' <<<"$block"
	grep -qF 'type  = "String"' <<<"$block"
	copy_tree
	tree_mutate envs/prod/main.tf 'count = var.enable_volume_parking ? 1 : 0

  name  = "/agent-host/config/parking_state_machine_arn"' 'count = 1

  name  = "/agent-host/config/parking_state_machine_arn"'
	block=$(tf_block "$TREE/envs/prod/main.tf" 'resource "aws_ssm_parameter" "parking_state_machine_arn" {')
	run ! grep -qF 'count = var.enable_volume_parking ? 1 : 0' <<<"$block"
}

@test "the CLI reads the parking mode before starting" {
	local body
	body=$(awk '/^cmd_start\(\) \{$/ { f = 1 } f { print } f && /^}$/ { exit }' bin/agent-host)
	[ "$(grep -n 'resolve_start_mode' <<<"$body" | head -1 | cut -d: -f1)" -lt "$(grep -n 'instance_state' <<<"$body" | head -1 | cut -d: -f1)" ]
	grep -q '^PARKING_FLAG_PARAM=/agent-host/config/volume_parking$' bin/agent-host
	grep -qE 'volume_parking *= *"enabled"' modules/host/ssm.tf
	grep -qE 'volume_parking' modules/host/ssm.tf
}
