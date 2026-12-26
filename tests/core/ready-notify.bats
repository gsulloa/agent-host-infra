#!/usr/bin/env bats
# Ready notifier (#62): emails once per boot when the runtime becomes healthy
# after a volume parking restore. Hermetic: all AGENT_HOST_* paths point at a tmpdir.

bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	NOTIFY="$REPO_ROOT/host/core/bin/agent-host-ready-notify"
	FAKE_RUNTIME="$REPO_ROOT/tests/fixtures/runtime-fake"
	FAKE_BIN="$REPO_ROOT/tests/fixtures/bin"
	TMPDIR_TEST=$(mktemp -d)
	export AGENT_HOST_ETC="$TMPDIR_TEST/etc"
	export AGENT_HOST_STATE_DIR="$TMPDIR_TEST/state"
	export AGENT_HOST_RUNTIME_DIR="$TMPDIR_TEST/opt"
	export AGENT_HOST_IMDS_TAG_DIR="$TMPDIR_TEST/tags"
	export AGENT_HOST_DRY_RUN=0
	export AGENT_HOST_RUN_AS=""
	export AGENT_HOST_BOOT_TIME=1766743200
	export AGENT_HOST_NOW=1766743260
	export FAKE_AWS_SNS_LOG="$TMPDIR_TEST/sns.log"
	export FAKE_SLEEP_LOG="$TMPDIR_TEST/sleeps"
	export FAKE_WALL_LOG="$TMPDIR_TEST/wall.log"
	export PATH="$FAKE_BIN:$PATH"
	mkdir -p "$AGENT_HOST_ETC" "$AGENT_HOST_STATE_DIR" "$AGENT_HOST_IMDS_TAG_DIR" "$AGENT_HOST_RUNTIME_DIR/runtime"
	cp "$FAKE_RUNTIME"/* "$AGENT_HOST_RUNTIME_DIR/runtime/"
	write_conf 'SNS_TOPIC_ARN="arn:aws:sns:us-east-1:123456789012:agent-host-alerts"'
}

teardown() {
	rm -rf "$TMPDIR_TEST"
}

# Writes idle.conf with the given SNS line and a 30 s ready timeout.
write_conf() {
	cat >"$AGENT_HOST_ETC/idle.conf" <<-CONF
		IDLE_LIMIT_MIN=30
		$1
		READY_NOTIFY_TIMEOUT=30
	CONF
}

# Writes the DataState tag with the given value.
tag() {
	printf '%s' "$1" >"$AGENT_HOST_IMDS_TAG_DIR/DataState"
}

started_tag() {
	tag "v=1 phase=${1:-started} progress=100 since=2025-12-26T10:00:00Z updated=${2:-2025-12-26T10:00:00Z} cycle=${3:-r-20251226T095500Z-1a2b3c}"
}

published() {
	[ -s "$FAKE_AWS_SNS_LOG" ]
}

@test "no DataState tag is a silent no-op" {
	run "$NOTIFY"
	[ "$status" -eq 0 ]
	run ! published
	[ ! -e "$FAKE_SLEEP_LOG" ]
}

@test "a malformed or v2 tag is ignored" {
	cd "$TMPDIR_TEST"
	for value in \
		'v=2 phase=started progress=100 since=2025-12-26T10:00:00Z updated=2025-12-26T10:00:00Z cycle=r-20251226T095500Z-1a2b3c' \
		'v=1 phase=started cycle=$(touch pwned)' \
		'v=1 phase=started; touch pwned cycle=r-20251226T095500Z-1a2b3c' \
		'v=1 phase=started cycle=r-1'; do
		tag "$value"
		run "$NOTIFY"
		[ "$status" -eq 0 ]
	done
	run ! published
	[ ! -e "$TMPDIR_TEST/pwned" ]
	[ ! -e "$REPO_ROOT/pwned" ]
	[ ! -e "$FAKE_SLEEP_LOG" ]
}

@test "a park or reconcile cycle does not notify" {
	started_tag started 2025-12-26T10:00:00Z p-20251226T095500Z-1a2b3c
	run "$NOTIFY"
	[ "$status" -eq 0 ]
	started_tag started 2025-12-26T10:00:00Z c-20251226T095500Z-1a2b3c
	run "$NOTIFY"
	[ "$status" -eq 0 ]
	started_tag parked
	run "$NOTIFY"
	[ "$status" -eq 0 ]
	run ! published
}

@test "a restore that becomes healthy notifies once per boot" {
	started_tag
	run "$NOTIFY"
	[ "$status" -eq 0 ]
	published
	grep -q 'Agent host listo' "$FAKE_AWS_SNS_LOG"
	grep -q 'r-20251226T095500Z-1a2b3c' "$FAKE_AWS_SNS_LOG"
	grep -q '60s' "$FAKE_AWS_SNS_LOG"
	[ -f "$AGENT_HOST_STATE_DIR/notified-ready-1766743200" ]
	[ "$(wc -l <"$FAKE_AWS_SNS_LOG")" -eq 1 ]
	run "$NOTIFY"
	[ "$status" -eq 0 ]
	[ "$(wc -l <"$FAKE_AWS_SNS_LOG")" -eq 1 ]
	# The tag value itself is never published.
	run ! grep -q 'v=1' "$FAKE_AWS_SNS_LOG"
}

@test "an unhealthy runtime reports not ready after the timeout" {
	started_tag
	FAKE_HEALTH_RC=1 run "$NOTIFY"
	[ "$status" -eq 0 ]
	[ "$(wc -l <"$FAKE_SLEEP_LOG")" -eq 3 ]
	grep -q 'no respondió sano' "$FAKE_AWS_SNS_LOG"
	run ! grep -q 'Agent host listo' "$FAKE_AWS_SNS_LOG"
	[ -f "$AGENT_HOST_STATE_DIR/notified-notready-1766743200" ]
}

@test "a tag from a previous cycle is ignored" {
	started_tag started 2025-12-26T07:00:00Z
	run "$NOTIFY"
	[ "$status" -eq 0 ]
	run ! published
	[ ! -e "$FAKE_SLEEP_LOG" ]
}

@test "restore:starting is accepted" {
	started_tag restore:starting 2025-12-26T09:59:00Z
	run "$NOTIFY"
	[ "$status" -eq 0 ]
	published
	grep -q 'Agent host listo' "$FAKE_AWS_SNS_LOG"
}

@test "no topic configured publishes nothing" {
	write_conf 'SNS_TOPIC_ARN=""'
	started_tag
	run "$NOTIFY"
	[ "$status" -eq 0 ]
	run ! published
	[ ! -e "$AGENT_HOST_STATE_DIR/notified-ready-1766743200" ]
}

@test "dry run only logs" {
	started_tag
	AGENT_HOST_DRY_RUN=1 run "$NOTIFY"
	[ "$status" -eq 0 ]
	[[ "$output" == *"dry-run: would notify"* ]]
	run ! published
	[ ! -e "$AGENT_HOST_STATE_DIR/notified-ready-1766743200" ]
}
