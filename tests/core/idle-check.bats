#!/usr/bin/env bats
# Core idle watcher tests. Hermetic: all AGENT_HOST_* paths point at a tmpdir.

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	CHECK="$REPO_ROOT/host/core/bin/agent-host-idle-check"
	FAKE_RUNTIME="$REPO_ROOT/tests/fixtures/runtime-fake"
	FAKE_BIN="$REPO_ROOT/tests/fixtures/bin"
	TMPDIR_TEST=$(mktemp -d)
	export AGENT_HOST_ETC="$TMPDIR_TEST/etc"
	export AGENT_HOST_STATE_DIR="$TMPDIR_TEST/state"
	export AGENT_HOST_RUNTIME_DIR="$TMPDIR_TEST/opt"
	export AGENT_HOST_RUN_DIR="$TMPDIR_TEST/run"
	export AGENT_HOST_LOCK_FILE="$TMPDIR_TEST/run/idle.lock"
	export AGENT_HOST_IMDS_TAG_DIR="$TMPDIR_TEST/tags"
	export AGENT_HOST_DRY_RUN=1
	export AGENT_HOST_METRICS=off
	export AGENT_HOST_RUN_AS=""
	export AGENT_HOST_SHELL_SESSIONS=0
	export AGENT_HOST_BOOT_TIME=1699990000
	export AGENT_HOST_NOW=1699990100
	export PATH="$TMPDIR_TEST/bin:$FAKE_BIN:$PATH"
	export FAKE_PRE_STOP_LOG="$TMPDIR_TEST/pre-stop.log"
	export FAKE_SYSTEMCTL_LOG="$TMPDIR_TEST/systemctl.log"
	export FAKE_WALL_LOG="$TMPDIR_TEST/wall.log"
	mkdir -p "$AGENT_HOST_ETC" "$AGENT_HOST_STATE_DIR" "$AGENT_HOST_RUN_DIR" \
		"$AGENT_HOST_IMDS_TAG_DIR" "$TMPDIR_TEST/bin" "$AGENT_HOST_RUNTIME_DIR/runtime"
	cp "$FAKE_RUNTIME"/* "$AGENT_HOST_RUNTIME_DIR/runtime/"
	cat >"$AGENT_HOST_ETC/idle.conf" <<'EOF'
IDLE_LIMIT_MIN=30
BOOT_GRACE_MIN=15
WARN_MIN=5
MAX_UPTIME_HOURS=12
SNS_TOPIC_ARN=""
METRICS_ENABLED=0
EOF
}

teardown() {
	rm -rf "$TMPDIR_TEST"
}

state() {
	jq -r "$1" "$AGENT_HOST_STATE_DIR/state.json"
}

@test "active adapter keeps the host and records last activity" {
	export AGENT_HOST_NOW=1700000000
	export FAKE_ACTIVITY_JSON='{"runtime":"fake","status":"ok","active":true,"signals":{},"reasons":[]}'

	run "$CHECK"

	[ "$status" -eq 0 ]
	[ "$(state '.decision')" = "keep" ]
	[ "$(state '.reason')" = "active" ]
	[ "$(state '.last_activity')" = "1700000000" ]
}

@test "idle past the limit runs pre-stop and powers off" {
	export AGENT_HOST_DRY_RUN=0
	export AGENT_HOST_NOW=1699993000
	export FAKE_ACTIVITY_JSON='{"runtime":"fake","status":"ok","active":false,"signals":{},"reasons":[]}'

	run "$CHECK"

	[ "$status" -eq 0 ]
	[ "$(state '.decision')" = "shutdown" ]
	[ "$(state '.reason')" = "idle" ]
	grep -q 'pre-stop' "$FAKE_PRE_STOP_LOG"
	grep -q 'poweroff' "$FAKE_SYSTEMCTL_LOG"
}

@test "unknown adapter does not keep the host and shuts down when idle" {
	export AGENT_HOST_NOW=1699993000

	run "$CHECK"

	[ "$status" -eq 0 ]
	[ "$(state '.decision')" = "shutdown" ]
	[ "$(state '.reason')" = "idle" ]
	jq -e '.runtime_signals == {}' "$AGENT_HOST_STATE_DIR/state.json"
}

@test "invalid adapter JSON behaves like unknown" {
	export AGENT_HOST_NOW=1699993000
	export FAKE_ACTIVITY_JSON='not json'

	run "$CHECK"

	[ "$status" -eq 0 ]
	[ "$(state '.decision')" = "shutdown" ]
	jq -e '.runtime_signals == {}' "$AGENT_HOST_STATE_DIR/state.json"
}

@test "adapter timeout is treated as inactive" {
	cat >"$TMPDIR_TEST/bin/timeout" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$TMPDIR_TEST/timeout.log"
exit 124
EOF
	chmod +x "$TMPDIR_TEST/bin/timeout"
	export AGENT_HOST_NOW=1699993000
	export FAKE_ACTIVITY_JSON='{"runtime":"fake","status":"ok","active":true}'

	run "$CHECK"

	[ "$status" -eq 0 ]
	[ "$(state '.decision')" = "shutdown" ]
	grep -q '15' "$TMPDIR_TEST/timeout.log"
}

@test "three adapter failures restart the unit once and reset the counter" {
	export AGENT_HOST_DRY_RUN=0
	export AGENT_HOST_NOW=1699990100
	jq -cn '{failures:2,last_restart:0,last_activity:1699990000}' >"$AGENT_HOST_STATE_DIR/state.json"

	run "$CHECK"

	[ "$status" -eq 0 ]
	[ "$(state '.failures')" -eq 0 ]
	[ "$(grep -c 'restart agent-host-runtime' "$FAKE_SYSTEMCTL_LOG")" -eq 1 ]

	run "$CHECK"

	[ "$(state '.failures')" -eq 1 ]
	[ "$(grep -c 'restart agent-host-runtime' "$FAKE_SYSTEMCTL_LOG")" -eq 1 ]
}

@test "boot grace keeps the host even with no activity" {
	export AGENT_HOST_NOW=1699990100

	run "$CHECK"

	[ "$(state '.decision')" = "keep" ]
	[ "$(state '.reason')" = "boot_grace" ]
}

@test "pinned host never shuts down by idle or max uptime" {
	printf 'disabled\n' >"$AGENT_HOST_IMDS_TAG_DIR/IdleShutdown"
	export AGENT_HOST_NOW=1700036800
	export FAKE_ACTIVITY_JSON='{"runtime":"fake","status":"ok","active":false,"signals":{},"reasons":[]}'

	run "$CHECK"

	[ "$(state '.decision')" = "keep" ]
	[ "$(state '.reason')" = "pinned" ]
	[ "$(state '.pinned')" = "true" ]
}

@test "a future hold keeps the host and an expired hold does not" {
	export AGENT_HOST_NOW=1699993000
	export FAKE_ACTIVITY_JSON='{"runtime":"fake","status":"ok","active":false,"signals":{},"reasons":[]}'
	printf '%s\n' "$((AGENT_HOST_NOW + 600))" >"$AGENT_HOST_STATE_DIR/hold-until"

	run "$CHECK"
	[ "$(state '.decision')" = "keep" ]
	[ "$(state '.reason')" = "hold" ]

	printf '%s\n' "$((AGENT_HOST_NOW - 1))" >"$AGENT_HOST_STATE_DIR/hold-until"
	run "$CHECK"
	[ "$(state '.decision')" = "shutdown" ]
	[ "$(state '.reason')" = "idle" ]
}

@test "max uptime shuts down even when active" {
	export AGENT_HOST_NOW=$((1699990000 + 13 * 3600))
	export FAKE_ACTIVITY_JSON='{"runtime":"fake","status":"ok","active":true,"signals":{},"reasons":[]}'

	run "$CHECK"

	[ "$(state '.decision')" = "shutdown" ]
	[ "$(state '.reason')" = "max_uptime" ]
}

@test "T-5 warning is sent once per episode" {
	export AGENT_HOST_NOW=1699991600
	export FAKE_ACTIVITY_JSON='{"runtime":"fake","status":"ok","active":false,"signals":{},"reasons":[]}'

	run "$CHECK"
	run "$CHECK"

	[ "$(wc -l <"$FAKE_WALL_LOG" | tr -d ' ')" -eq 1 ]
}

@test "interactive shell sessions do not keep the host alive" {
	export AGENT_HOST_NOW=1699993000
	export AGENT_HOST_SHELL_SESSIONS=1
	export FAKE_ACTIVITY_JSON='{"runtime":"fake","status":"ok","active":false,"signals":{},"reasons":[]}'

	run "$CHECK"

	[ "$status" -eq 0 ]
	[ "$(state '.decision')" = "shutdown" ]
	[ "$(state '.reason')" = "idle" ]
	[ "$(state '.core_signals.shell_sessions_active')" = "1" ]
}

@test "a new activity episode warns again near T-5" {
	export AGENT_HOST_NOW=1699991600
	export FAKE_ACTIVITY_JSON='{"runtime":"fake","status":"ok","active":false,"signals":{},"reasons":[]}'
	run "$CHECK"

	export AGENT_HOST_NOW=1699991620
	export FAKE_ACTIVITY_JSON='{"runtime":"fake","status":"ok","active":true,"signals":{},"reasons":[]}'
	run "$CHECK"

	export AGENT_HOST_NOW=1699993200
	export FAKE_ACTIVITY_JSON='{"runtime":"fake","status":"ok","active":false,"signals":{},"reasons":[]}'
	run "$CHECK"

	[ "$(wc -l <"$FAKE_WALL_LOG" | tr -d ' ')" -eq 2 ]
}

@test "a concurrent run exits without touching state" {
	export FAKE_ACTIVITY_SLEEP=2
	"$CHECK" >/dev/null 2>&1 &
	first=$!
	sleep 0.3

	run "$CHECK"
	wait "$first"

	[ "$status" -eq 0 ]
	echo "$output" | grep -q 'already running'
}

@test "setup lease keeps idle host until bounded deadline without touching operator hold" {
 export AGENT_HOST_NOW=1699993000
 export FAKE_ACTIVITY_JSON='{"status":"ok","active":false}'
 mkdir -p "$AGENT_HOST_RUN_DIR/setup-holds/session.test"
 chmod 755 "$AGENT_HOST_RUN_DIR/setup-holds/session.test"
 printf 1699992900 > "$AGENT_HOST_RUN_DIR/setup-holds/session.test/start"
 printf 1699996500 > "$AGENT_HOST_RUN_DIR/setup-holds/session.test/until"
 printf 1699992999 > "$AGENT_HOST_STATE_DIR/hold-until"
 run "$CHECK"
 [ "$status" -eq 0 ]
 [ "$(state '.reason')" = setup ]
 [ "$(cat "$AGENT_HOST_STATE_DIR/hold-until")" = 1699992999 ]
 export AGENT_HOST_NOW=1699996500
 run "$CHECK"
 [ "$(state '.reason')" = idle ]
}

@test "corrupt and unbounded setup leases never pin a host" {
 export AGENT_HOST_NOW=1699993000
 mkdir -p "$AGENT_HOST_RUN_DIR/setup-holds/session.test"
 printf 1699992900 > "$AGENT_HOST_RUN_DIR/setup-holds/session.test/start"
 for until in 1699996501 invalid 999999999999999999999999999; do
  printf '%s' "$until" > "$AGENT_HOST_RUN_DIR/setup-holds/session.test/until"
  run "$CHECK"
  [ "$(state '.reason')" = idle ]
 done
}

@test "pin max uptime and operator hold retain priority over setup lease" {
 export AGENT_HOST_NOW=1700040000
 mkdir -p "$AGENT_HOST_RUN_DIR/setup-holds/session.test"
 printf 1700039900 > "$AGENT_HOST_RUN_DIR/setup-holds/session.test/start"
 printf 1700043500 > "$AGENT_HOST_RUN_DIR/setup-holds/session.test/until"
 run "$CHECK"
 [ "$(state '.reason')" = max_uptime ]
 printf disabled > "$AGENT_HOST_IMDS_TAG_DIR/IdleShutdown"
 run "$CHECK"
 [ "$(state '.reason')" = pinned ]
 printf enabled > "$AGENT_HOST_IMDS_TAG_DIR/IdleShutdown"
 export AGENT_HOST_NOW=1699993000
 printf 1699992900 > "$AGENT_HOST_RUN_DIR/setup-holds/session.test/start"
 printf 1699996500 > "$AGENT_HOST_RUN_DIR/setup-holds/session.test/until"
 printf 1699996000 > "$AGENT_HOST_STATE_DIR/hold-until"
 run "$CHECK"
 [ "$(state '.reason')" = hold ]
}
