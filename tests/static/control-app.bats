#!/usr/bin/env bats
# Control app: API behaviour (stubbed SDK), static invariants and Terraform
# guard rails. Hermetic: no AWS, no network.

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
}

@test "control handler tests pass and leave no bytecode behind" {
	PYTHONDONTWRITEBYTECODE=1 run python3 tests/static/control_handler_test.py
	[ "$status" -eq 0 ]
	[ ! -d lambda/control/__pycache__ ]
}

@test "control lambda sources parse" {
	run python3 -B -c "import ast,sys; [ast.parse(open(f).read()) for f in sys.argv[1:]]" lambda/control/*.py
	[ "$status" -eq 0 ]
}

@test "control code cannot run arbitrary commands or destroy resources" {
	! grep -rniE 'AWS-RunShellScript|TerminateInstances|DeleteTags|delete_tags' lambda/control --include='*.py'
}

@test "control auth compares in constant time and uses the host-only cookie prefix" {
	grep -q 'hmac.compare_digest' lambda/control/auth.py
	grep -q '__Host-' lambda/control/auth.py
}
