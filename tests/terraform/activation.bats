#!/usr/bin/env bats
# Volume parking 6/6 (#64): the activation plan never destroys or replaces the
# live data volume or the instance. Runs the real, locked AWS provider offline
# against a synthetic prod state (tests/fixtures/terraform) that still manages
# data_v2: the removed blocks of modules/host/storage.tf must forget the volume
# and its attachment, and the negatives prove what would happen without them.
# `plan -refresh=false` never calls AWS (fake credentials, unreachable endpoints).

bats_require_minimum_version 1.5.0

load helpers

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
	offline_setup
}

# All top-level removed blocks of the host storage file $1.
removed_blocks() { awk '/^removed[ \t]*\{/ { f = 1 } f { print } f && /^}/ { f = 0; print "" }' "$1"; }

# Plans scenario $2 in fixture dir $1 and writes plan.json; keeps the plan
# output in $output through `run`, status 0 = planned, 1 = error.
plan_activation() {
	python3 "$REPO_ROOT/tests/fixtures/terraform/stopped_instance_state.py" "$2" >"$1/terraform.tfstate"
	terraform -chdir="$1" plan -refresh=false -lock=false -input=false -no-color -out="$1/plan.bin" || return 1
	terraform -chdir="$1" show -json "$1/plan.bin" >"$1/plan.json"
}

# Builds the activation fixture in $1 with the removed blocks of storage file $2.
activation_fixture() {
	removed_blocks "$2" >"$1.removed.tf"
	instance_fixture modules/host/compute.tf "$1" "$1.removed.tf"
}

# Succeeds when plan JSON $1 forgets exactly the addresses of $2 (sorted, space separated).
forgets_exactly() {
	[[ "$(jq -r '[.resource_changes[] | select(.change.actions == ["forget"]) | .address] | sort | join(" ")' "$1")" == "$2" ]]
}

# Succeeds when plan JSON $1 deletes nothing and leaves the instance alone.
nothing_destroyed() {
	jq -e '([.resource_changes[] | select(.change.actions | index("delete"))] | length == 0) and
		(.resource_changes[] | select(.address == "aws_instance.host") | .change.actions == ["no-op"])' "$1" >/dev/null
}

@test "activation forgets data_v2 without destroying it or touching the instance" {
	local d="$BATS_TEST_TMPDIR/a"
	activation_fixture "$d" modules/host/storage.tf
	run plan_activation "$d" activation
	[ "$status" -eq 0 ]
	[[ "$output" == *"0 to destroy"* ]]
	[[ "$output" == *"will no longer be managed by Terraform"* ]]
	forgets_exactly "$d/plan.json" 'aws_ebs_volume.data_v2[0] aws_volume_attachment.data_v2[0]'
	nothing_destroyed "$d/plan.json"
}

@test "activation also forgets the unmoved addresses" {
	local d="$BATS_TEST_TMPDIR/u"
	activation_fixture "$d" modules/host/storage.tf
	run plan_activation "$d" activation-unmoved
	[ "$status" -eq 0 ]
	[[ "$output" == *"0 to destroy"* ]]
	forgets_exactly "$d/plan.json" 'aws_ebs_volume.data_v2 aws_volume_attachment.data_v2'
	nothing_destroyed "$d/plan.json"
}

@test "without the removed blocks the live volume would be destroyed" {
	local d="$BATS_TEST_TMPDIR/n"
	: >"$BATS_TEST_TMPDIR/empty.tf"
	instance_fixture modules/host/compute.tf "$d" "$BATS_TEST_TMPDIR/empty.tf"
	run plan_activation "$d" activation
	[ "$status" -eq 0 ]
	[[ "$output" == *"will be destroyed"* ]]
	run ! nothing_destroyed "$d/plan.json"
	[ "$(jq -r '[.resource_changes[] | select(.change.actions | index("delete")) | .address] | sort | join(" ")' "$d/plan.json")" = 'aws_ebs_volume.data_v2[0] aws_volume_attachment.data_v2[0]' ]
}

@test "removed with destroy = true would destroy the volume" {
	local d="$BATS_TEST_TMPDIR/t"
	removed_blocks modules/host/storage.tf >"$BATS_TEST_TMPDIR/removed.tf"
	sed 's/destroy = false/destroy = true/' "$BATS_TEST_TMPDIR/removed.tf" >"$BATS_TEST_TMPDIR/removed-true.tf"
	! cmp -s "$BATS_TEST_TMPDIR/removed.tf" "$BATS_TEST_TMPDIR/removed-true.tf"
	instance_fixture modules/host/compute.tf "$d" "$BATS_TEST_TMPDIR/removed-true.tf"
	run plan_activation "$d" activation
	[ "$status" -eq 0 ]
	run ! nothing_destroyed "$d/plan.json"
	jq -e '[.resource_changes[] | select(.address | test("data_v2")) | .change.actions | index("delete")] | all' "$d/plan.json" >/dev/null
}

@test "the pre-activation configuration cannot drop the volume" {
	local d="$BATS_TEST_TMPDIR/p"
	# What modules/host/storage.tf declared before #64 with the flag on, and no removed blocks.
	cat >"$BATS_TEST_TMPDIR/pre64.tf" <<-'TF'
		resource "aws_ebs_volume" "data_v2" {
		  count             = 0
		  availability_zone = "us-east-1a"
		  size              = 100
		  type              = "gp3"
		  encrypted         = true

		  lifecycle {
		    prevent_destroy = true
		  }
		}
	TF
	instance_fixture modules/host/compute.tf "$d" "$BATS_TEST_TMPDIR/pre64.tf"
	run plan_activation "$d" activation
	[ "$status" -ne 0 ]
	[[ "$output" == *"cannot be destroyed"* ]]
}

@test "plan JSON shape used by scripts/plan-guard.sh" {
	local d="$BATS_TEST_TMPDIR/s"
	activation_fixture "$d" modules/host/storage.tf
	run plan_activation "$d" activation
	[ "$status" -eq 0 ]
	jq -e '[.resource_changes[] | select(.change.actions == ["forget"])] | length == 2 and all(.type != null and (.change.actions == ["forget"]))' "$d/plan.json" >/dev/null
	jq -e '.format_version != null and (.resource_changes | type == "array")' "$d/plan.json" >/dev/null
	cp "$d/plan.json" "$BATS_TEST_TMPDIR/plan.json"
}
