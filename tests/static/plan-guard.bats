#!/usr/bin/env bats
# Volume parking 6/6 (#64): scripts/plan-guard.sh checks the saved plans of the
# activation applies. The fixtures are trimmed from the real plan JSON of
# tests/terraform/activation.bats; every negative mutates a copy with jq and
# must fail with exit 1 and a STOP line.

bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
	FIX="tests/fixtures/plan-guard"
	command -v jq >/dev/null 2>&1 || {
		[[ "${STRICT:-0}" != 1 ]] || {
			echo "jq is required" >&2
			return 1
		}
		skip "jq is missing"
	}
}

# guard PHASE FILE: runs the guard with FILE on stdin.
guard() { scripts/plan-guard.sh "$1" <"$2"; }

# edit FIXTURE JQ-FILTER: writes the mutated fixture to $BATS_TEST_TMPDIR/m.json,
# failing when the filter changed nothing.
edit() {
	jq "$2" "$FIX/$1.json" >"$BATS_TEST_TMPDIR/m.json"
	if cmp -s "$FIX/$1.json" "$BATS_TEST_TMPDIR/m.json"; then
		echo "mutation not applied: $2" >&2
		return 1
	fi
}

# bad PHASE: the guard must stop (status 1, STOP on stderr) on $BATS_TEST_TMPDIR/m.json.
bad() {
	run -1 --separate-stderr guard "$1" "$BATS_TEST_TMPDIR/m.json"
	[[ "$stderr" == *"STOP"* ]]
	[[ "$stderr" == *"do not apply"* ]]
}

@test "apply2 accepts the activation plan and lists the forgets" {
	run guard apply2 "$FIX/apply2-ok.json"
	[ "$status" -eq 0 ]
	[[ "$output" == *"PLAN-GUARD apply2: OK ("* ]]
	[[ "$output" == *"forget module.host.aws_ebs_volume.data_v2[0]"* ]]
}

@test "apply2 accepts forget addresses without the index" {
	edit apply2-ok 'walk(if type == "string" then sub("data_v2\\[0\\]"; "data_v2") else . end)'
	run guard apply2 "$BATS_TEST_TMPDIR/m.json"
	[ "$status" -eq 0 ]
}

@test "apply2 accepts the replacement of the host bundle object" {
	edit apply2-ok '.resource_changes += [{address: "module.host.aws_s3_object.host_bundle", type: "aws_s3_object", change: {actions: ["create", "delete"]}}]'
	run guard apply2 "$BATS_TEST_TMPDIR/m.json"
	[ "$status" -eq 0 ]
	[[ "$output" == *"create,delete module.host.aws_s3_object.host_bundle"* ]]
}

@test "apply2 stops when the instance is replaced or updated" {
	edit apply2-ok '(.resource_changes[] | select(.address == "module.host.aws_instance.host") | .change.actions) = ["delete", "create"]'
	bad apply2
	edit apply2-ok '(.resource_changes[] | select(.address == "module.host.aws_instance.host") | .change.actions) = ["update"]'
	bad apply2
}

@test "apply2 stops on a missing, extra or deleted forget" {
	edit apply2-ok '.resource_changes |= map(select(.address != "module.host.aws_volume_attachment.data_v2[0]"))'
	bad apply2
	edit apply2-ok '(.resource_changes[] | select(.address == "module.parking[0].aws_dynamodb_table.parking") | .change.actions) = ["forget"]'
	bad apply2
	edit apply2-ok '(.resource_changes[] | select(.address == "module.host.aws_ebs_volume.data_v2[0]") | .change.actions) = ["delete"]'
	bad apply2
}

@test "apply2 stops when the bundle is only deleted" {
	edit apply2-ok '.resource_changes += [{address: "module.host.aws_s3_object.host_bundle", type: "aws_s3_object", change: {actions: ["delete"]}}]'
	bad apply2
}

@test "apply2 stops on a rule that is not DISABLED, or when the parking resources are missing" {
	edit apply2-ok '(.resource_changes[] | select(.address == "module.parking[0].aws_cloudwatch_event_rule.stopped") | .change.after.state) = "ENABLED"'
	bad apply2
	edit apply2-ok '.resource_changes |= map(select(.address != "module.parking[0].aws_sfn_state_machine.parking"))'
	bad apply2
	edit apply2-ok '.resource_changes |= map(select(.address != "module.parking[0].aws_rbin_rule.cycle_snapshots"))'
	bad apply2
	edit apply2-ok '(.resource_changes[] | select(.address == "module.host.aws_dlm_lifecycle_policy.daily") | .change.after.state) = "ENABLED"'
	bad apply2
}

@test "apply2 stops when a data volume would be created" {
	edit apply2-ok '.resource_changes += [{address: "module.host.aws_ebs_volume.data_live[0]", type: "aws_ebs_volume", change: {actions: ["create"]}}]'
	bad apply2
}

@test "apply3 accepts only the two rules turning ENABLED" {
	run guard apply3 "$FIX/apply3-ok.json"
	[ "$status" -eq 0 ]
	[[ "$output" == *"PLAN-GUARD apply3: OK (0 create, 2 update, 0 forget, 0 delete)"* ]]
}

@test "apply3 stops on one rule, an extra update, a bundle replacement or a rule left DISABLED" {
	edit apply3-ok '.resource_changes |= map(select(.address != "module.parking[0].aws_cloudwatch_event_rule.reconcile"))'
	bad apply3
	edit apply3-ok '.resource_changes += [{address: "module.host.aws_ssm_parameter.bundle_key", type: "aws_ssm_parameter", change: {actions: ["update"]}}]'
	bad apply3
	edit apply3-ok '.resource_changes += [{address: "module.host.aws_s3_object.host_bundle", type: "aws_s3_object", change: {actions: ["create", "delete"]}}]'
	bad apply3
	edit apply3-ok '(.resource_changes[] | select(.address == "module.parking[0].aws_cloudwatch_event_rule.stopped") | .change.after.state) = "DISABLED"'
	bad apply3
}

@test "usage errors exit 2" {
	run -2 scripts/plan-guard.sh
	run -2 scripts/plan-guard.sh apply1 <"$FIX/apply2-ok.json"
	run -2 --separate-stderr guard apply2 /dev/null
	run -2 --separate-stderr scripts/plan-guard.sh apply2 <<<'not json'
	[[ "$stderr" == *"STOP: stdin is not the JSON of a saved plan"* ]]
	run -2 --separate-stderr scripts/plan-guard.sh apply2 <<<'{"format_version":"1.0","values":{}}'
	[[ "$stderr" == *"STOP: stdin is not the JSON of a saved plan"* ]]
}

@test "a PATH without jq stops with status 2" {
	local bash_path
	bash_path=$(command -v bash)
	run -2 --separate-stderr env PATH="$BATS_TEST_TMPDIR/empty" "$bash_path" scripts/plan-guard.sh apply2 <"$FIX/apply2-ok.json"
	[[ "$stderr" == *"jq is required"* ]]
}
