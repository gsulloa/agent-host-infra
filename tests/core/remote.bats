#!/usr/bin/env bats
# agent-host-remote tests. Hermetic: all AGENT_HOST_* paths point at a tmpdir.

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	REMOTE="$REPO_ROOT/host/core/bin/agent-host-remote"
	FAKE_RUNTIME="$REPO_ROOT/tests/fixtures/runtime-fake"
	FAKE_BIN="$REPO_ROOT/tests/fixtures/bin"
	TMPDIR_TEST=$(mktemp -d)
	export AGENT_HOST_ETC="$TMPDIR_TEST/etc"
	export AGENT_HOST_STATE_DIR="$TMPDIR_TEST/state"
	export AGENT_HOST_RUNTIME_DIR="$TMPDIR_TEST/opt"
	export AGENT_HOST_RUN_AS=""
	export AGENT_HOST_DRY_RUN=0
	export AGENT_HOST_BOOT_TIME=1699990000
	export AGENT_HOST_NOW=1700000000
	export PATH="$TMPDIR_TEST/bin:$FAKE_BIN:$PATH"
	export ORDER_LOG="$TMPDIR_TEST/order.log"
	export FAKE_PRE_STOP_LOG="$ORDER_LOG"
	export FAKE_SYSTEMCTL_LOG="$ORDER_LOG"
	mkdir -p "$AGENT_HOST_ETC" "$AGENT_HOST_STATE_DIR" "$TMPDIR_TEST/bin" \
		"$AGENT_HOST_RUNTIME_DIR/runtime"
	cp "$FAKE_RUNTIME"/* "$AGENT_HOST_RUNTIME_DIR/runtime/"
	cat >"$TMPDIR_TEST/bin/sync" <<'SH'
#!/usr/bin/env bash
printf 'sync\n' >>"$ORDER_LOG"
SH
	chmod +x "$TMPDIR_TEST/bin/sync"
}

teardown() {
	rm -rf "$TMPDIR_TEST"
}

full_state() {
	cat >"$AGENT_HOST_STATE_DIR/state.json" <<'EOF2'
{"runtime":"x","idle_seconds":120,"core_signals":{"shell_sessions_active":1},"runtime_signals":{"secret":"s3cr3t"},"runtime_reasons":["a"],"hold_until":0,"pinned":false,"decision":"keep","reason":"active","last_activity":1699999900,"failures":0,"last_restart":0,"uptime_seconds":9990,"updated_at":1699999990}
EOF2
}

@test "status ignores a hold from a previous boot and never emits leading-zero numbers" {
	printf '1700003600\n' >"$AGENT_HOST_STATE_DIR/hold-until"
	run "$REMOTE" status
	[ "$status" -eq 0 ]
	[ "$(echo "$output" | jq -r .hold_until)" = 1700003600 ]

	touch -t 202301010000 "$AGENT_HOST_STATE_DIR/hold-until"
	run "$REMOTE" status
	[ "$status" -eq 0 ]
	[ "$(echo "$output" | jq -r .hold_until)" = 0 ]
	[ -e "$AGENT_HOST_STATE_DIR/hold-until" ]

	printf '0999\n' >"$AGENT_HOST_STATE_DIR/hold-until"
	run "$REMOTE" status
	[ "$status" -eq 0 ]
	echo "$output" | jq -e . >/dev/null
	[ "$(echo "$output" | jq -r .hold_until)" = 0 ]

	printf 'IDLE_LIMIT_MIN=045\n' >"$AGENT_HOST_ETC/idle.conf"
	run "$REMOTE" status
	[ "$status" -eq 0 ]
	echo "$output" | jq -e '.limits.idle_limit_min == 30' >/dev/null
}

@test "status emits an allowlisted compact JSON line" {
	full_state
	run "$REMOTE" status
	[ "$status" -eq 0 ]
	echo "$output" | jq -e . >/dev/null
	[ "${#output}" -lt 2048 ]
	[ "$(echo "$output" | jq -c 'keys')" = '["boot_time","health","hold_until","limits","now","state","v"]' ]
	[ "$(echo "$output" | jq -c '.state | keys')" = '["decision","hold_until","idle_seconds","pinned","reason","runtime","updated_at","uptime_seconds"]' ]
	[[ "$output" != *runtime_signals* ]]
	[[ "$output" != *s3cr3t* ]]
}

@test "status reports health from the runtime probe" {
	FAKE_HEALTH_RC=0 run "$REMOTE" status
	[ "$(echo "$output" | jq -r .health)" = healthy ]
	FAKE_HEALTH_RC=1 run "$REMOTE" status
	[ "$(echo "$output" | jq -r .health)" = unhealthy ]
	rm "$AGENT_HOST_RUNTIME_DIR/runtime/health.sh"
	run "$REMOTE" status
	[ "$(echo "$output" | jq -r .health)" = missing ]
}

@test "status tolerates a missing or corrupt state file" {
	run "$REMOTE" status
	[ "$status" -eq 0 ]
	[ "$(echo "$output" | jq -c .state)" = null ]
	printf 'not json' >"$AGENT_HOST_STATE_DIR/state.json"
	run "$REMOTE" status
	[ "$status" -eq 0 ]
	[ "$(echo "$output" | jq -c .state)" = null ]
}

@test "status emits exactly one JSON line even with several values in state.json" {
	printf '{"idle_seconds":1}\n{"idle_seconds":2}\n' >"$AGENT_HOST_STATE_DIR/state.json"
	run "$REMOTE" status
	[ "$status" -eq 0 ]
	[ "${#lines[@]}" -eq 1 ]
	[ "$(echo "$output" | jq -c .state)" = null ]
	full_state
	run "$REMOTE" status
	[ "${#lines[@]}" -eq 1 ]
	[ "$(echo "$output" | jq -r .state.idle_seconds)" = 120 ]
}

@test "status nulls fields with unexpected content" {
	cat >"$AGENT_HOST_STATE_DIR/state.json" <<'EOF2'
{"reason":"$(id)","decision":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","idle_seconds":-5,"pinned":"yes","runtime":"x"}
EOF2
	run "$REMOTE" status
	[ "$status" -eq 0 ]
	[ "$(echo "$output" | jq -c .state.reason)" = null ]
	[ "$(echo "$output" | jq -c .state.decision)" = null ]
	[ "$(echo "$output" | jq -c .state.idle_seconds)" = null ]
	[ "$(echo "$output" | jq -c .state.pinned)" = null ]
	[ "$(echo "$output" | jq -r .state.runtime)" = x ]
}

@test "status reads limits from idle.conf and falls back to defaults" {
	run "$REMOTE" status
	[ "$(echo "$output" | jq -c .limits)" = '{"idle_limit_min":30,"boot_grace_min":15,"warn_min":5,"max_uptime_hours":12}' ]
	cat >"$AGENT_HOST_ETC/idle.conf" <<'EOF2'
IDLE_LIMIT_MIN=45
BOOT_GRACE_MIN=abc
WARN_MIN=7
MAX_UPTIME_HOURS=8
EOF2
	run "$REMOTE" status
	[ "$(echo "$output" | jq -c .limits)" = '{"idle_limit_min":45,"boot_grace_min":15,"warn_min":7,"max_uptime_hours":8}' ]
}

@test "hold writes hold-until and zero clears it" {
	run "$REMOTE" hold 3600
	[ "$status" -eq 0 ]
	[ "$output" = '{"hold_until":1700003600}' ]
	[ "$(cat "$AGENT_HOST_STATE_DIR/hold-until")" = 1700003600 ]
	run "$REMOTE" status
	[ "$(echo "$output" | jq -r .hold_until)" = 1700003600 ]
	run "$REMOTE" hold 0
	[ "$status" -eq 0 ]
	[ "$output" = '{"hold_until":0}' ]
	[ ! -e "$AGENT_HOST_STATE_DIR/hold-until" ]
}

@test "hold rejects invalid values without touching files" {
	local value
	for value in -1 1e3 1.5 '$(id)' 43201 '' ' 1' 0123; do
		run "$REMOTE" hold "$value"
		[ "$status" -eq 2 ]
		[ ! -e "$AGENT_HOST_STATE_DIR/hold-until" ]
	done
	run "$REMOTE" hold 3600 extra
	[ "$status" -eq 2 ]
	[ ! -e "$AGENT_HOST_STATE_DIR/hold-until" ]
}

@test "hold accepts the 12 hour limit" {
	run "$REMOTE" hold 43200
	[ "$status" -eq 0 ]
	[ "$output" = '{"hold_until":1700043200}' ]
}

@test "stop in dry-run does nothing" {
	AGENT_HOST_DRY_RUN=1 run "$REMOTE" stop
	[ "$status" -eq 0 ]
	[[ "$output" == *'{"stop":"dry_run"}'* ]]
	[ ! -e "$ORDER_LOG" ]
}

@test "stop runs pre-stop, stops the runtime, syncs and schedules poweroff in order" {
	run "$REMOTE" stop
	[ "$status" -eq 0 ]
	[[ "$output" == *'{"stop":"scheduled"}'* ]]
	[ "$(sed -n 1p "$ORDER_LOG")" = "pre-stop" ]
	[ "$(sed -n 2p "$ORDER_LOG")" = "stop agent-host-runtime" ]
	[ "$(sed -n 3p "$ORDER_LOG")" = "sync" ]
	[[ "$(sed -n 4p "$ORDER_LOG")" == 'systemd-run --on-active=5 '*'systemctl poweroff' ]]
	[ "$(wc -l <"$ORDER_LOG" | tr -d ' ')" = 4 ]
}

@test "stop continues when pre-stop fails" {
	cat >"$AGENT_HOST_RUNTIME_DIR/runtime/pre-stop.sh" <<'SH'
#!/usr/bin/env bash
exit 1
SH
	run "$REMOTE" stop
	[ "$status" -eq 0 ]
	grep -q 'systemd-run' "$ORDER_LOG"
}

@test "stop continues when pre-stop times out" {
	printf '#!/usr/bin/env bash\nexit 124\n' >"$TMPDIR_TEST/bin/timeout"
	chmod +x "$TMPDIR_TEST/bin/timeout"
	run "$REMOTE" stop
	[ "$status" -eq 0 ]
	grep -q 'systemd-run' "$ORDER_LOG"
}

@test "stop powers off directly when systemd-run fails" {
	FAKE_SYSTEMD_RUN_RC=1 run "$REMOTE" stop
	[ "$status" -eq 0 ]
	grep -qx 'poweroff' "$ORDER_LOG"
}

@test "unknown subcommand and missing arguments exit 2" {
	run "$REMOTE" bogus
	[ "$status" -eq 2 ]
	run "$REMOTE"
	[ "$status" -eq 2 ]
	run "$REMOTE" hold
	[ "$status" -eq 2 ]
	run "$REMOTE" status extra
	[ "$status" -eq 2 ]
	run "$REMOTE" stop extra
	[ "$status" -eq 2 ]
}
