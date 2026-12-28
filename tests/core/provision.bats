#!/usr/bin/env bats
bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	TEST_TMP=$(mktemp -d)
	mkdir -p "$TEST_TMP/bin"
	export CALLS="$TEST_TMP/calls"
	: >"$CALLS"
	export PATH="$TEST_TMP/bin:$PATH"
}
teardown() { rm -rf "$TEST_TMP"; }

# Fake aws: AWS_FAKE_VERSION is the first output line, followed by 2 MiB of
# padding so an early-exiting reader would break the pipe; AWS_FAKE_RC is its status.
fake_aws() {
	cat >"$TEST_TMP/bin/aws" <<'S'
#!/usr/bin/env bash
printf '%s\n' "$AWS_FAKE_VERSION"
head -c 2097152 /dev/zero | tr '\0' x
printf '\n'
exit "${AWS_FAKE_RC:-0}"
S
	chmod +x "$TEST_TMP/bin/aws"
}

# install_awscli_v2 extracted from provision; run() records instead of acting.
run_install_awscli() {
	run bash -c 'set -euo pipefail
  die() { printf "%s\n" "$*" >&2; exit 1; }
  run() { printf "%s\n" "$*" >>"$CALLS"; }
  eval "$(sed -n "/^install_awscli_v2() {\$/,/^}\$/p" "$1")"
  install_awscli_v2' _ "$REPO_ROOT/host/core/provision"
}

@test "awscli v2 with large output is detected and skips the install" {
	fake_aws
	export AWS_FAKE_VERSION='aws-cli/2.17.0 Python/3.12'
	run_install_awscli
	[ "$status" -eq 0 ]
	[ ! -s "$CALLS" ]
}

@test "awscli v1 is replaced" {
	fake_aws
	export AWS_FAKE_VERSION='aws-cli/1.29.0 Python/3.9'
	run_install_awscli
	[ "$status" -eq 0 ]
	grep -q '^curl ' "$CALLS"
}

@test "awscli v2 whose version command fails is reinstalled" {
	fake_aws
	export AWS_FAKE_VERSION='aws-cli/2.17.0 Python/3.12' AWS_FAKE_RC=1
	run_install_awscli
	[ "$status" -eq 0 ]
	grep -q '^curl ' "$CALLS"
}
