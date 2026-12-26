#!/usr/bin/env bats
# Volume parking 3/6 (#61): with enable_volume_parking off the IAM policies of
# the start paths must render exactly as before the change. The policy document
# of each module is extracted, its references replaced with literals and rendered
# offline by the real, locked AWS provider (a pure local computation, no AWS
# calls), then compared with the JSON rendered before #61 (tests/fixtures/terraform).

bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
	MIRROR="$REPO_ROOT/envs/prod/.terraform/providers"
	AWS_VERSION=$(awk '/provider "registry.terraform.io\/hashicorp\/aws"/ { f = 1 } f && /version *=/ { gsub(/[" ]/, "", $0); sub(/version=/, ""); print; exit }' envs/prod/.terraform.lock.hcl)
	if ! command -v terraform >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1 ||
		[[ -z "$AWS_VERSION" || ! -d "$MIRROR/registry.terraform.io/hashicorp/aws/$AWS_VERSION" ]]; then
		[[ "${STRICT:-0}" != 1 ]] || {
			echo "terraform, jq and the locked aws provider (terraform -chdir=envs/prod init -backend=false) are required" >&2
			return 1
		}
		skip "terraform, jq or the locked aws provider in envs/prod/.terraform is missing"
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
	FIXTURES="$REPO_ROOT/tests/fixtures/terraform"
	ARN='arn:aws:ec2:us-east-1:123456789012:instance/i-0123456789abcdef0'
}

# Renders the policy document block $3 of terraform file $1 with the parking
# flag set to $4 (false|true), prints it as sorted JSON. Every reference of the
# block must be replaced, otherwise the extraction drifted and fails.
render_policy() {
	local src=$1 out=$2 name=$3 flag=$4 block
	mkdir -p "$out"
	block=$(awk -v hdr="data \"aws_iam_policy_document\" \"$name\" {" 'index($0, hdr) == 1 { f = 1 } f { print } f && /^}/ { exit }' "$src")
	[[ -n "$block" ]] || return 1
	block=$(sed -E \
		-e "s#var\\.volume_parking_enabled#$flag#g" \
		-e 's#var\.instance_arn#"arn:aws:ec2:us-east-1:123456789012:instance/i-0123456789abcdef0"#g' \
		-e 's#var\.kms_key_arn#"arn:aws:kms:us-east-1:123456789012:key/11111111-2222-3333-4444-555555555555"#g' \
		-e 's#\$\{var\.region\}#us-east-1#g' \
		-e 's#local\.token_param_arn#"arn:aws:ssm:us-east-1:123456789012:parameter/agent-host/token"#g' \
		-e 's#local\.session_key_param_arn#"arn:aws:ssm:us-east-1:123456789012:parameter/agent-host/session-key"#g' \
		-e 's#aws_ssm_document\.remote_(status|hold|stop)\.arn#"arn:aws:ssm:us-east-1:123456789012:document/agent-host-\1"#g' \
		-e 's#"\$\{aws_cloudwatch_log_group\.[a-z]+\.arn\}:\*"#"arn:aws:logs:us-east-1:123456789012:log-group:/aws/lambda/agent-host:*"#g' <<<"$block")
	if grep -vE '^[[:space:]]*#' <<<"$block" | grep -qE '(var|data|local|module)\.|aws_[a-z_]+\.[a-z_]+'; then
		echo "unresolved reference in the policy block" >&2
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
		  access_key                  = "offline-render-only"
		  secret_key                  = "offline-render-only"
		  skip_credentials_validation = true
		  skip_requesting_account_id  = true
		  skip_metadata_api_check     = true
		  skip_region_validation      = true
		}
		output "json" {
		  value = data.aws_iam_policy_document.$name.json
		}
	TF
	printf '%s\n' "$block" >>"$out/main.tf"
	terraform -chdir="$out" init -input=false -no-color >/dev/null
	terraform -chdir="$out" apply -auto-approve -input=false -no-color >/dev/null
	terraform -chdir="$out" output -raw json | jq -S .
}

@test "remote start policy renders exactly as before with the flag off" {
	render_policy modules/remote_start/main.tf "$BATS_TEST_TMPDIR/rs-off" lambda false >"$BATS_TEST_TMPDIR/rs-off.json"
	jq -S . "$FIXTURES/remote_start_policy_before.json" | diff - "$BATS_TEST_TMPDIR/rs-off.json"
}

@test "remote start policy loses only StartInstances with the flag on" {
	render_policy modules/remote_start/main.tf "$BATS_TEST_TMPDIR/rs-on" lambda true >"$BATS_TEST_TMPDIR/rs-on.json"
	! grep -q 'ec2:StartInstances' "$BATS_TEST_TMPDIR/rs-on.json"
	jq -S '.Statement |= map(select(.Sid != "StartInstance"))' "$FIXTURES/remote_start_policy_before.json" | diff - "$BATS_TEST_TMPDIR/rs-on.json"
}

@test "the render helper detects a changed flag-off policy" {
	sed 's#for_each = var.volume_parking_enabled ? \[\] : \[1\]#for_each = []#' modules/remote_start/main.tf >"$BATS_TEST_TMPDIR/main.tf"
	! cmp -s modules/remote_start/main.tf "$BATS_TEST_TMPDIR/main.tf"
	render_policy "$BATS_TEST_TMPDIR/main.tf" "$BATS_TEST_TMPDIR/mut" lambda false >"$BATS_TEST_TMPDIR/mut.json"
	run ! diff <(jq -S . "$FIXTURES/remote_start_policy_before.json") "$BATS_TEST_TMPDIR/mut.json"
}

@test "control app policy renders exactly as before with the flag off" {
	render_policy modules/control_app/iam.tf "$BATS_TEST_TMPDIR/ca-off" control false >"$BATS_TEST_TMPDIR/ca-off.json"
	jq -S . "$FIXTURES/control_app_policy_before.json" | diff - "$BATS_TEST_TMPDIR/ca-off.json"
}

@test "control app policy loses only StartInstances and CreateGrant with the flag on" {
	render_policy modules/control_app/iam.tf "$BATS_TEST_TMPDIR/ca-on" control true >"$BATS_TEST_TMPDIR/ca-on.json"
	! grep -q 'ec2:StartInstances' "$BATS_TEST_TMPDIR/ca-on.json"
	! grep -q 'kms:CreateGrant' "$BATS_TEST_TMPDIR/ca-on.json"
	jq -S '.Statement |= (map(select(.Sid != "StartEncryptedVolumes")) | map(if .Sid == "StartStopInstance" then .Action = "ec2:StopInstances" else . end))' \
		"$FIXTURES/control_app_policy_before.json" | diff - "$BATS_TEST_TMPDIR/ca-on.json"
}

@test "the render helper detects a changed control app policy" {
	sed 's#var.volume_parking_enabled ? \[\] : \[1\]#[]#' modules/control_app/iam.tf >"$BATS_TEST_TMPDIR/iam.tf"
	! cmp -s modules/control_app/iam.tf "$BATS_TEST_TMPDIR/iam.tf"
	render_policy "$BATS_TEST_TMPDIR/iam.tf" "$BATS_TEST_TMPDIR/mut2" control false >"$BATS_TEST_TMPDIR/mut2.json"
	run ! diff <(jq -S . "$FIXTURES/control_app_policy_before.json") "$BATS_TEST_TMPDIR/mut2.json"
}
