#!/usr/bin/env bats
# Activity adapter tests. No bats-support/bats-assert dependencies.

bats_require_minimum_version 1.5.0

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

@test "real 0.22.3 metric pairs keep the host active" {
	export FAKE_PASEO_LS="$FIXTURES/paseo-ls-idle.json"
	cp "$FIXTURES/daemon-log-0.22.3.jsonl" "$PASEO_HOME/daemon.log"

	run "$ADAPTER"

	[ "$status" -eq 0 ]
	echo "$output" | jq -e '.active == true'
	echo "$output" | jq -e '.signals.recent_client_requests == 3'
	echo "$output" | jq -e '.signals.log_ok == true'
}

@test "client-requests sums 0.22.3 pairs and skips old, untimestamped and unrelated lines" {
	requests=$("$REPO_ROOT/host/runtimes/paseo/lib/client-requests.sh" \
		--since 120 --now 1700000100 --log "$FIXTURES/daemon-log-0.22.3.jsonl")

	[ "$requests" -eq 3 ]
}

@test "only heartbeats, pings and agent polling do not keep the host active" {
	export FAKE_PASEO_LS="$FIXTURES/paseo-ls-idle.json"
	cp "$FIXTURES/daemon-log-0.22.3-idle.jsonl" "$PASEO_HOME/daemon.log"

	run "$ADAPTER"

	[ "$status" -eq 0 ]
	echo "$output" | jq -e '.active == false'
	echo "$output" | jq -e '.status == "ok"'
	echo "$output" | jq -e '.signals.recent_client_requests == 0'
}

@test "a metrics line without a timestamp never counts" {
	export FAKE_PASEO_LS="$FIXTURES/paseo-ls-idle.json"
	sed -n '5p' "$FIXTURES/daemon-log-0.22.3.jsonl" >"$PASEO_HOME/daemon.log"

	requests=$("$REPO_ROOT/host/runtimes/paseo/lib/client-requests.sh" \
		--since 120 --now 1700000100 --log "$PASEO_HOME/daemon.log")
	[ "$requests" -eq 0 ]

	run "$ADAPTER"
	[ "$status" -eq 0 ]
	run ! jq -e '.active == true' <<<"$output"
}

@test "periodic usage polling with idle agents does not keep the host active" {
	export FAKE_PASEO_LS="$FIXTURES/paseo-ls-idle.json"
	cp "$FIXTURES/daemon-log-0.22.3-host-idle-usage.jsonl" "$PASEO_HOME/daemon.log"

	requests=$("$REPO_ROOT/host/runtimes/paseo/lib/client-requests.sh" \
		--since 120 --now 1700000100 --log "$PASEO_HOME/daemon.log")
	[ "$requests" -eq 0 ]

	run "$ADAPTER"

	[ "$status" -eq 0 ]
	echo "$output" | jq -e '.active == false and .status == "ok"'
	echo "$output" | jq -e '.signals.recent_client_requests == 0 and .reasons == []'
}

@test "a running agent stays active with periodic usage polling" {
	export FAKE_PASEO_LS="$FIXTURES/paseo-ls-running.json"
	cp "$FIXTURES/daemon-log-0.22.3-host-idle-usage.jsonl" "$PASEO_HOME/daemon.log"

	run "$ADAPTER"

	[ "$status" -eq 0 ]
	echo "$output" | jq -e '.active == true and .signals.running_agents >= 1'
	echo "$output" | jq -e '.signals.recent_client_requests == 0'
}

@test "real client activity mixed with usage polling keeps its exact count" {
	export FAKE_PASEO_LS="$FIXTURES/paseo-ls-idle.json"
	cp "$FIXTURES/daemon-log-0.22.3-host-idle-usage.jsonl" "$PASEO_HOME/daemon.log"
	printf '%s\n' '{"time":1700000090000,"msg":"ws_runtime_metrics","inboundSessionRequestTypesTop":[["usage.list_reports.request",1],["send_agent_message_request",2]]}' >>"$PASEO_HOME/daemon.log"

	requests=$("$REPO_ROOT/host/runtimes/paseo/lib/client-requests.sh" \
		--since 120 --now 1700000100 --log "$PASEO_HOME/daemon.log")
	[ "$requests" -eq 2 ]

	run "$ADAPTER"

	[ "$status" -eq 0 ]
	echo "$output" | jq -e '.active == true and .signals.recent_client_requests == 2'
	echo "$output" | jq -e '.reasons == ["recent_client_requests:2"]'
}

make_root_fakes() {
	cat >"$TMPDIR_TEST/bin/id" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
-u) echo 0 ;;
"-u agent") echo 1001 ;;
*) exit 1 ;;
esac
FAKE
	chmod +x "$TMPDIR_TEST/bin/id"
}

make_runuser_fake() {
	export RUNUSER_LOG="$TMPDIR_TEST/runuser.log"
	: >"$RUNUSER_LOG"
	cat >"$TMPDIR_TEST/bin/runuser" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$RUNUSER_LOG"
while [[ $# -gt 0 && "$1" != -- ]]; do shift; done
shift
exec "$@"
FAKE
	chmod +x "$TMPDIR_TEST/bin/runuser"
}

@test "as root the CLI probe runs as the agent user" {
	make_root_fakes
	make_runuser_fake
	export FAKE_PASEO_LS="$FIXTURES/paseo-ls-running.json"
	cp "$FIXTURES/daemon-log-empty.log" "$PASEO_HOME/daemon.log"

	run "$ADAPTER"

	[ "$status" -eq 0 ]
	echo "$output" | jq -e '.signals.running_agents == 1'
	grep -q -- '-u agent -- env HOME=/home/agent' "$RUNUSER_LOG"
	grep -q 'paseo ls -g --background --json' "$RUNUSER_LOG"
}

@test "as a regular user the CLI probe does not use runuser" {
	make_runuser_fake
	export FAKE_PASEO_LS="$FIXTURES/paseo-ls-running.json"
	cp "$FIXTURES/daemon-log-empty.log" "$PASEO_HOME/daemon.log"

	run "$ADAPTER"

	[ "$status" -eq 0 ]
	run ! test -s "$RUNUSER_LOG"
}
