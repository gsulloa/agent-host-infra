#!/usr/bin/env bats
# Remote start: auth happens before AWS, token lives in an out-of-band SecureString and the
# Function URL is public only with the bearer check.

bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
}

@test "start handler returns 401 before any EC2 call (stubbed SDK)" {
	run python3 tests/static/start_handler_test.py
	[ "$status" -eq 0 ]
}

@test "start handler compares tokens in constant time" {
	grep -q 'hmac.compare_digest' lambda/start.py
}

@test "remote start lambda has one-instance, start-only IAM" {
	grep -q 'ec2:StartInstances' modules/remote_start/main.tf
	grep -q 'reserved_concurrent_executions' modules/remote_start/main.tf
	! grep -q 'ec2:TerminateInstances' modules/remote_start/main.tf
}

@test "remote start token has a fixed name and stays out of Terraform" {
	grep -qE 'remote_start_token_param_name *= *"/agent-host/remote-start/token"' modules/host/ssm.tf
	grep -qE 'from *= *aws_ssm_parameter.remote_start_token' modules/host/ssm.tf
	run ! grep -qE '^resource "aws_ssm_parameter" "remote_start_token"' modules/host/ssm.tf
	grep -qF 'put_agent_secret /agent-host/remote-start/token --generate' docs/remote-start.md
}

@test "function URL is NONE only because the handler enforces the bearer" {
	grep -q 'authorization_type *= *"NONE"' modules/remote_start/main.tf
	grep -q '_authorized(event)' lambda/start.py
}

@test "start handler fails closed on placeholder or short tokens" {
	grep -q 'PLACEHOLDER = "REPLACE_ME"' lambda/start.py
	grep -q 'MIN_TOKEN_LENGTH = 32' lambda/start.py
	grep -q 'TOKEN_TTL_SECONDS = 300' lambda/start.py
	grep -q '_token_usable(' lambda/start.py
	# The old unbounded cache must be gone.
	run ! grep -qE '^_token_cache = None$' lambda/start.py
	# Nothing request- or secret-derived is logged.
	run ! grep -nE '(print|write)\(.*(presented|expected|header|event\))' lambda/start.py
}
