#!/usr/bin/env bats
# Health and connect adapter tests with fake curl/paseo.

bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../../../.." && pwd)
	HEALTH="$REPO_ROOT/host/runtimes/paseo/health.sh"
	CONNECT="$REPO_ROOT/host/runtimes/paseo/connect.sh"
	FAKE_SRC="$REPO_ROOT/tests/fixtures/paseo"
	TMPDIR_TEST=$(mktemp -d)
	mkdir -p "$TMPDIR_TEST/bin" "$TMPDIR_TEST/home"
	cp "$FAKE_SRC/paseo" "$TMPDIR_TEST/bin/paseo"
	cat >"$TMPDIR_TEST/bin/curl" <<'EOF'
#!/usr/bin/env bash
exit "${FAKE_CURL_RC:-0}"
EOF
	chmod +x "$TMPDIR_TEST/bin/curl"
	export PATH="$TMPDIR_TEST/bin:$PATH"
	export PASEO_HOME="$TMPDIR_TEST/home"
	export FAKE_PASEO_CONNECTED=reachable
	export FAKE_CURL_RC=0
}

teardown() {
	rm -rf "$TMPDIR_TEST"
}

@test "health succeeds with a healthy endpoint and reachable daemon" {
	run "$HEALTH"
	[ "$status" -eq 0 ]
}

@test "health fails when the HTTP endpoint is unhealthy" {
	export FAKE_CURL_RC=1
	run "$HEALTH"
	[ "$status" -ne 0 ]
}

@test "health fails when the daemon is not reachable" {
	export FAKE_PASEO_CONNECTED=unreachable
	run "$HEALTH"
	[ "$status" -ne 0 ]
}

@test "connect --info does not print credentials" {
	run "$CONNECT" --info
	[ "$status" -eq 0 ]
	! echo "$output" | grep -Eiq 'token|password|bearer'
}

@test "connect --info prints a valid client command" {
	run "$CONNECT" --info

	[ "$status" -eq 0 ]
	[[ "$output" == *'paseo --host ssh://agent-host status'* ]]
	run ! grep -q 'agent-host connect$' <<<"$output"
}
