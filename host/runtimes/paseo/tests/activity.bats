#!/usr/bin/env bats
# Activity adapter tests. No bats-support/bats-assert dependencies.

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../../../.." && pwd)
	ADAPTER="$REPO_ROOT/host/runtimes/paseo/activity.sh"
	FIXTURES="$REPO_ROOT/host/runtimes/paseo/fixtures"
	FAKE_SRC="$REPO_ROOT/tests/fixtures/paseo"
	TMPDIR_TEST=$(mktemp -d)
	mkdir -p "$TMPDIR_TEST/home" "$TMPDIR_TEST/bin"
	cp "$FAKE_SRC/paseo" "$TMPDIR_TEST/bin/paseo"
	cp "$FAKE_SRC/paseo-fail" "$TMPDIR_TEST/bin/paseo-fail"
	export PASEO_HOME="$TMPDIR_TEST/home"
	export CLIENT_REQUESTS_NOW=1700000100
	export PATH="$TMPDIR_TEST/bin:$PATH"
}

teardown() {
	rm -rf "$TMPDIR_TEST"
}

@test "running agent keeps the host active" {
	cp "$FIXTURES/daemon-log-empty.log" "$PASEO_HOME/daemon.log"
	export FAKE_PASEO_LS="$FIXTURES/paseo-ls-running.json"

	run "$ADAPTER"

	[ "$status" -eq 0 ]
	echo "$output" | jq -e '.active == true'
	echo "$output" | jq -e '.signals.running_agents >= 1'
}

@test "recent client requests keep the host active" {
	export FAKE_PASEO_LS="$FIXTURES/paseo-ls-idle.json"
	cp "$FIXTURES/daemon-log-metrics.log" "$PASEO_HOME/daemon.log"

	run "$ADAPTER"

	[ "$status" -eq 0 ]
	echo "$output" | jq -e '.active == true'
	echo "$output" | jq -e '.signals.recent_client_requests == 6'
}

@test "idle agents and an old log are inactive" {
	export FAKE_PASEO_LS="$FIXTURES/paseo-ls-idle.json"
	cp "$FIXTURES/daemon-log-empty.log" "$PASEO_HOME/daemon.log"

	run "$ADAPTER"

	[ "$status" -eq 0 ]
	echo "$output" | jq -e '.active == false'
	echo "$output" | jq -e '.status == "ok"'
}

@test "a failing CLI yields unknown and inactive without failing" {
	mv "$TMPDIR_TEST/bin/paseo" "$TMPDIR_TEST/bin/paseo.disabled"
	mv "$TMPDIR_TEST/bin/paseo-fail" "$TMPDIR_TEST/bin/paseo"

	run "$ADAPTER"

	[ "$status" -eq 0 ]
	echo "$output" | jq -e '.active == false'
	echo "$output" | jq -e '.status == "unknown"'
}

@test "invalid JSON yields unknown and inactive" {
	printf 'not json\n' >"$TMPDIR_TEST/invalid.json"
	export FAKE_PASEO_LS="$TMPDIR_TEST/invalid.json"

	run "$ADAPTER"

	[ "$status" -eq 0 ]
	echo "$output" | jq -e '.active == false'
	echo "$output" | jq -e '.status == "unknown"'
}

@test "client-requests ignores excluded keys and old windows" {
	requests=$("$REPO_ROOT/host/runtimes/paseo/lib/client-requests.sh" \
		--since 120 --now 1700000100 --log "$FIXTURES/daemon-log-metrics.log")

	[ "$requests" -eq 6 ]
}
