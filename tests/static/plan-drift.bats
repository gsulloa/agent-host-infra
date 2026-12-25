#!/usr/bin/env bats
# Plan drift guards: stopped instance, bundle object and alert email stay stable.

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
}

@test "stopped host plan does not replace the instance" {
	block=$(awk '/resource "aws_instance" "host"/{f=1} f&&/lifecycle \{/{l=1} l{print} l&&/^  \}/{exit}' modules/host/compute.tf)
	grep -E '^[[:space:]]*ignore_changes = \[' <<<"$block" | grep -Eq '[[, ]associate_public_ip_address[],]'
	grep -Eq '^[[:space:]]*associate_public_ip_address[[:space:]]*=[[:space:]]*true' modules/host/compute.tf
	grep -Eq 'map_public_ip_on_launch[[:space:]]*=[[:space:]]*true' modules/network/main.tf
}

@test "host bundle is created before destroy without a dependency cycle" {
	block=$(awk '/resource "aws_s3_object" "host_bundle"/{f=1} f{print} f&&/^}/{exit}' modules/host/bundle.tf)
	[[ "$block" == *"create_before_destroy = true"* ]]
	# The bundle must not depend on the SSM parameter that points at it.
	[[ "$block" != *"aws_ssm_parameter.bundle_key"* ]]
	grep -q 'aws_s3_object.host_bundle.key' modules/host/bundle.tf
}

@test "alert_email stays out of the repo" {
	grep -q 'check "alert_email_configured"' envs/prod/main.tf
	git check-ignore -q envs/prod/local.auto.tfvars
	files=$(git ls-files '*.tf' '*.tfvars')
	run grep -E '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}' $files
	[ "$status" -eq 1 ]
}
