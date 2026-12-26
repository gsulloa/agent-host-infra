#!/usr/bin/env bats
# Volume parking 1/6 (#59): the stopped host instance without root or data
# volumes plans no changes. Runs the real, locked AWS provider offline: the
# aws_instance block is extracted from modules/host/compute.tf, references are
# replaced with literals, synthetic states (tests/fixtures/terraform) stand in
# for what a refresh stores, and `plan -refresh=false` never calls AWS (fake
# credentials, unreachable endpoints).

bats_require_minimum_version 1.5.0

load helpers

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
	offline_setup
}

# Plans scenario $2 in fixture dir $1; exit 0 = no changes, 2 = changes, 1 = error.
plan_scenario() {
	python3 "$REPO_ROOT/tests/fixtures/terraform/stopped_instance_state.py" "$2" >"$1/terraform.tfstate"
	terraform -chdir="$1" plan -refresh=false -lock=false -input=false -no-color -detailed-exitcode
}

@test "the extracted fixture keeps the real lifecycle and resolves every reference" {
	instance_fixture modules/host/compute.tf "$BATS_TEST_TMPDIR/f"
	grep -q 'prevent_destroy = true' "$BATS_TEST_TMPDIR/f/main.tf"
	grep -Eq 'ignore_changes = \[.*root_block_device.*\]' "$BATS_TEST_TMPDIR/f/main.tf"
	# A new reference in the block makes the fixture fail instead of drifting.
	sed 's#instance_type                        = var.instance_type#instance_type = var.other#' modules/host/compute.tf >"$BATS_TEST_TMPDIR/compute.tf"
	run ! instance_fixture "$BATS_TEST_TMPDIR/compute.tf" "$BATS_TEST_TMPDIR/g"
}

@test "a parked instance without root or data volumes plans no changes" {
	local s
	instance_fixture modules/host/compute.tf "$BATS_TEST_TMPDIR/f"
	for s in stale empty resized otherkey datadev datastate; do
		run plan_scenario "$BATS_TEST_TMPDIR/f" "$s"
		[ "$status" -eq 0 ] || { echo "$s: $output" >&2; return 1; }
		[[ "$output" == *"No changes."* ]]
	done
}

@test "without root_block_device in ignore_changes the parked instance is replaced or updated" {
	sed -E 's/, root_block_device//' modules/host/compute.tf >"$BATS_TEST_TMPDIR/compute.tf"
	! cmp -s modules/host/compute.tf "$BATS_TEST_TMPDIR/compute.tf"
	instance_fixture "$BATS_TEST_TMPDIR/compute.tf" "$BATS_TEST_TMPDIR/n"
	run plan_scenario "$BATS_TEST_TMPDIR/n" empty
	[ "$status" -eq 1 ]
	[[ "$output" == *"must be replaced"* && "$output" == *"cannot be destroyed"* ]]
	run plan_scenario "$BATS_TEST_TMPDIR/n" resized
	[ "$status" -eq 2 ]
	[[ "$output" == *"update in-place"* ]]
}

@test "without tags[\"DataState\"] in ignore_changes the parking tag would show as a change" {
	sed -E 's/ tags\["DataState"\],//' modules/host/compute.tf >"$BATS_TEST_TMPDIR/compute.tf"
	! cmp -s modules/host/compute.tf "$BATS_TEST_TMPDIR/compute.tf"
	instance_fixture "$BATS_TEST_TMPDIR/compute.tf" "$BATS_TEST_TMPDIR/d"
	run plan_scenario "$BATS_TEST_TMPDIR/d" datastate
	[ "$status" -eq 2 ]
	[[ "$output" == *"update in-place"* ]]
}

@test "an unexpected ebs_optimized drift is stopped by prevent_destroy, never applied" {
	instance_fixture modules/host/compute.tf "$BATS_TEST_TMPDIR/f"
	run plan_scenario "$BATS_TEST_TMPDIR/f" ebsoptfalse
	[ "$status" -eq 1 ]
	[[ "$output" == *"cannot be destroyed"* ]]
}

@test "a root size edit hidden by ignore_changes warns without blocking the plan" {
	instance_fixture modules/host/compute.tf "$BATS_TEST_TMPDIR/f"
	run plan_scenario "$BATS_TEST_TMPDIR/f" resized
	[ "$status" -eq 0 ]
	[[ "$output" == *"Check block assertion failed"* && "$output" == *"No changes."* ]]
	run plan_scenario "$BATS_TEST_TMPDIR/f" stale
	[ "$status" -eq 0 ]
	[[ "$output" != *"Check block assertion failed"* ]]
}
