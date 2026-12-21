#!/usr/bin/env bats
setup() {
 REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
 TEST_TMP=$(mktemp -d)
 export AGENT_HOST_CONFIG="$TEST_TMP/config" AWS_CALLS="$TEST_TMP/calls"
 export INSTANCE_ID=i-fake AWS_PROFILE=GulloaAdmin HEALTH_RETRIES=1 HEALTH_INTERVAL=0 SSM_ONLINE_TIMEOUT=5
 mkdir "$TEST_TMP/bin"
 cp "$REPO_ROOT/tests/fixtures/setup/aws" "$TEST_TMP/bin/aws"
 printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_TMP/bin/session-manager-plugin"
 chmod +x "$TEST_TMP/bin/"*
 export PATH="$TEST_TMP/bin:$PATH"
 CLI="$REPO_ROOT/bin/agent-host"
 PTY="$REPO_ROOT/tests/fixtures/setup/pty.py"
 unset SETUP_AWS_MODE SETUP_INSTANCE_STATE SETUP_SESSION_RC
}
teardown() { rm -rf "$TEST_TMP"; }

@test "setup fails before AWS without three terminal descriptors" {
 run "$CLI" setup
 [ "$status" -eq 1 ]
 [[ "$output" == *'requires a real terminal'* ]]
 [ ! -e "$AWS_CALLS" ]
}

@test "setup uses fixed JSON command after default preference proof and running health" {
 run python3 "$PTY" "$CLI" setup
 [ "$status" -eq 0 ]
 jq -es 'map(select(index("start-session"))) | length == 1' "$AWS_CALLS"
 jq -es 'map(select(index("start-session"))) | .[0] | last | fromjson | .command | length == 1 and .[0] == "sudo /usr/bin/env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin TERM=xterm-256color /bin/bash --noprofile --norc /opt/agent-host/core/bin/agent-host-setup"' "$AWS_CALLS"
 ! rg 'start-instances' "$AWS_CALLS"
 [ "$AWS_PROFILE" = GulloaAdmin ]
}

@test "stopped setup starts waits and propagates the interactive session result" {
 export SETUP_INSTANCE_STATE=stopped SETUP_SESSION_RC=130
 run python3 "$PTY" "$CLI" setup
 [ "$status" -eq 130 ]
 rg 'start-instances' "$AWS_CALLS"
 rg 'instance-running' "$AWS_CALLS"
}

@test "recorded unknown denied and malformed preferences fail closed before startup" {
 for mode in s3 cw profile unknown invalid denied network document; do
  export SETUP_AWS_MODE=$mode
  rm -f "$AWS_CALLS"
  run python3 "$PTY" "$CLI" setup
  [ "$status" -eq 1 ]
  [ -s "$AWS_CALLS" ]
  ! rg 'describe-instances|start-session|send-command' "$AWS_CALLS"
 done
}

@test "verified empty preferences continue but missing remote bundle requests explicit update" {
 export SETUP_AWS_MODE=missing
 run python3 "$PTY" "$CLI" setup
 [ "$status" -eq 1 ]
 [[ "$output" == *'deployed bundle lacks setup'* ]]
 ! rg 'start-session' "$AWS_CALLS"
 ! rg 'agent-host-provision|fetch-bundle' "$AWS_CALLS"
}

@test "health failure never opens authentication session" {
 export SETUP_AWS_MODE=health
 run python3 "$PTY" "$CLI" setup
 [ "$status" -eq 1 ]
 [[ "$output" == *'health did not pass'* ]]
 ! rg 'start-session' "$AWS_CALLS"
}

@test "missing plugin and invalid instance fail before AWS" {
 mkdir "$TEST_TMP/minimal"
 for tool in bash python3 dirname jq mktemp chmod rm grep; do ln -s "$(command -v "$tool")" "$TEST_TMP/minimal/$tool"; done
 cp "$REPO_ROOT/tests/fixtures/setup/aws" "$TEST_TMP/minimal/aws"
 run env PATH="$TEST_TMP/minimal" python3 "$PTY" "$CLI" setup
 [ "$status" -eq 1 ]
 [[ "$output" == *'missing required command: session-manager-plugin'* ]]
 [ ! -e "$AWS_CALLS" ]
 export INSTANCE_ID='i-$(touch bad)'
 run python3 "$PTY" "$CLI" setup
 [ "$status" -eq 1 ]
 [ ! -e "$AWS_CALLS" ]
}
