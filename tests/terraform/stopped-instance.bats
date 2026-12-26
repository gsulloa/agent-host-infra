#!/usr/bin/env bats
# Volume parking 1/6 (#59): the stopped host instance without root or data
# volumes plans no changes. Runs the real, locked AWS provider offline: the
# aws_instance block is extracted from modules/host/compute.tf, references are
# replaced with literals, synthetic states (tests/fixtures/terraform) stand in
# for what a refresh stores, and `plan -refresh=false` never calls AWS (fake
# credentials, unreachable endpoints).

bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
	MIRROR="$REPO_ROOT/envs/prod/.terraform/providers"
	AWS_VERSION=$(awk '/provider "registry.terraform.io\/hashicorp\/aws"/ { f = 1 } f && /version *=/ { gsub(/[" ]/, "", $0); sub(/version=/, ""); print; exit }' envs/prod/.terraform.lock.hcl)
	if ! command -v terraform >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1 ||
		[[ -z "$AWS_VERSION" || ! -d "$MIRROR/registry.terraform.io/hashicorp/aws/$AWS_VERSION" ]]; then
		[[ "${STRICT:-0}" != 1 ]] || {
			echo "terraform, python3 and the locked aws provider (terraform -chdir=envs/prod init -backend=false) are required" >&2
			return 1
		}
		skip "terraform, python3 or the locked aws provider in envs/prod/.terraform is missing"
	fi
	export TF_CLI_CONFIG_FILE="$BATS_TEST_TMPDIR/cli.tfrc" TF_IN_AUTOMATION=1 AWS_EC2_METADATA_DISABLED=true
	unset TF_PLUGIN_CACHE_DIR AWS_PROFILE AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
	cat >"$TF_CLI_CONFIG_FILE" <<-CFG
		provider_installation {
		  filesystem_mirror {
		    path    = "$MIRROR"
		    include = ["registry.terraform.io/hashicorp/aws"]
		  }
		}
	CFG
}

# Writes an offline root module in $2 from the aws_instance block of $1.
fixture() {
	local src=$1 out=$2 block check
	mkdir -p "$out"
	block=$(awk 'index($0, "resource \"aws_instance\" \"host\" {") == 1 { f = 1 } f { print } f && /^}/ { exit }' "$src")
	[[ -n "$block" ]] || return 1
	check=$(awk 'index($0, "check \"root_volume_size_applied\" {") == 1 { f = 1 } f { print } f && /^}/ { exit }' "$src")
	[[ -n "$check" ]] || return 1
	block+=$'\n\n'"${check//var.enable_volume_parking/false}"
	block=$(awk '
		/user_data = templatefile\(/ { print "  user_data = \"#cloud-config\\n\""; skip = 1; next }
		skip && /^  \}\)$/ { skip = 0; next }
		skip { next }
		{ print }' <<<"$block")
	block=$(sed -E \
		-e 's#data\.aws_ssm_parameter\.ubuntu\.value#"ami-0123456789abcdef0"#' \
		-e 's#var\.instance_type#"m7g.large"#' \
		-e 's#var\.subnet_id#"subnet-0123456789abcdef0"#' \
		-e 's#var\.security_group_id#"sg-0123456789abcdef0"#' \
		-e 's#aws_iam_instance_profile\.host\.name#"agent-host-host"#' \
		-e 's#one\(aws_key_pair\.host\[\*\]\.key_name\)#null#' \
		-e 's#var\.root_volume_gb#30#' \
		-e 's#var\.kms_key_arn#"arn:aws:kms:us-east-1:123456789012:key/11111111-2222-3333-4444-555555555555"#' \
		-e 's#merge\(var\.tags, \{#merge({}, {#' \
		-e 's#\$\{var\.name\}#agent-host#' <<<"$block")
	# Every reference must have been replaced, otherwise the fixture drifted.
	if grep -vE '^[[:space:]]*#' <<<"$block" | sed 's/aws_instance\.host\.//g' | grep -qE '(var|data|local|module)\.|aws_[a-z_]+\.[a-z_]+|templatefile'; then
		echo "unresolved reference in the instance block" >&2
		return 1
	fi
	cat >"$out/main.tf" <<-TF
		terraform {
		  required_providers {
		    aws = { source = "hashicorp/aws", version = "$AWS_VERSION" }
		  }
		}
		provider "aws" {
		  region                      = "us-east-1"
		  access_key                  = "offline-plan-only"
		  secret_key                  = "offline-plan-only"
		  skip_credentials_validation = true
		  skip_requesting_account_id  = true
		  skip_metadata_api_check     = true
		  skip_region_validation      = true
		  endpoints {
		    ec2 = "http://127.0.0.1:9"
		    sts = "http://127.0.0.1:9"
		  }
		}
	TF
	printf '%s\n' "$block" >>"$out/main.tf"
	terraform -chdir="$out" init -input=false -no-color >/dev/null
}

# Plans scenario $2 in fixture dir $1; exit 0 = no changes, 2 = changes, 1 = error.
plan_scenario() {
	python3 "$REPO_ROOT/tests/fixtures/terraform/stopped_instance_state.py" "$2" >"$1/terraform.tfstate"
	terraform -chdir="$1" plan -refresh=false -lock=false -input=false -no-color -detailed-exitcode
}

@test "the extracted fixture keeps the real lifecycle and resolves every reference" {
	fixture modules/host/compute.tf "$BATS_TEST_TMPDIR/f"
	grep -q 'prevent_destroy = true' "$BATS_TEST_TMPDIR/f/main.tf"
	grep -Eq 'ignore_changes = \[.*root_block_device.*\]' "$BATS_TEST_TMPDIR/f/main.tf"
	# A new reference in the block makes the fixture fail instead of drifting.
	sed 's#instance_type                        = var.instance_type#instance_type = var.other#' modules/host/compute.tf >"$BATS_TEST_TMPDIR/compute.tf"
	run ! fixture "$BATS_TEST_TMPDIR/compute.tf" "$BATS_TEST_TMPDIR/g"
}

@test "a parked instance without root or data volumes plans no changes" {
	local s
	fixture modules/host/compute.tf "$BATS_TEST_TMPDIR/f"
	for s in stale empty resized otherkey datadev datastate; do
		run plan_scenario "$BATS_TEST_TMPDIR/f" "$s"
		[ "$status" -eq 0 ] || { echo "$s: $output" >&2; return 1; }
		[[ "$output" == *"No changes."* ]]
	done
}

@test "without root_block_device in ignore_changes the parked instance is replaced or updated" {
	sed -E 's/, root_block_device//' modules/host/compute.tf >"$BATS_TEST_TMPDIR/compute.tf"
	! cmp -s modules/host/compute.tf "$BATS_TEST_TMPDIR/compute.tf"
	fixture "$BATS_TEST_TMPDIR/compute.tf" "$BATS_TEST_TMPDIR/n"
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
	fixture "$BATS_TEST_TMPDIR/compute.tf" "$BATS_TEST_TMPDIR/d"
	run plan_scenario "$BATS_TEST_TMPDIR/d" datastate
	[ "$status" -eq 2 ]
	[[ "$output" == *"update in-place"* ]]
}

@test "an unexpected ebs_optimized drift is stopped by prevent_destroy, never applied" {
	fixture modules/host/compute.tf "$BATS_TEST_TMPDIR/f"
	run plan_scenario "$BATS_TEST_TMPDIR/f" ebsoptfalse
	[ "$status" -eq 1 ]
	[[ "$output" == *"cannot be destroyed"* ]]
}

@test "a root size edit hidden by ignore_changes warns without blocking the plan" {
	fixture modules/host/compute.tf "$BATS_TEST_TMPDIR/f"
	run plan_scenario "$BATS_TEST_TMPDIR/f" resized
	[ "$status" -eq 0 ]
	[[ "$output" == *"Check block assertion failed"* && "$output" == *"No changes."* ]]
	run plan_scenario "$BATS_TEST_TMPDIR/f" stale
	[ "$status" -eq 0 ]
	[[ "$output" != *"Check block assertion failed"* ]]
}
