#!/usr/bin/env bats
setup() {
 REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
 TEST_TMP=$(mktemp -d)
 export AGENT_HOST_CONFIG="$TEST_TMP/config" AWS_CALLS="$TEST_TMP/calls"
 export INSTANCE_ID=i-fake AWS_PROFILE=example HEALTH_RETRIES=1 HEALTH_INTERVAL=0 SSM_ONLINE_TIMEOUT=5
 mkdir "$TEST_TMP/bin"
 cp "$REPO_ROOT/tests/fixtures/setup/aws" "$TEST_TMP/bin/aws"
 printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_TMP/bin/session-manager-plugin"
 chmod +x "$TEST_TMP/bin/"*
 export PATH="$TEST_TMP/bin:$PATH"
 CLI="$REPO_ROOT/bin/agent-host"
 PTY="$REPO_ROOT/tests/fixtures/setup/pty.py"
 unset SETUP_AWS_MODE SETUP_INSTANCE_STATE SETUP_SESSION_RC SETUP_REMOTE_RC SETUP_RESULT_MODE SETUP_SESSION_CANARY SETUP_SIGNAL_LOCAL SETUP_AWS_ERROR_FORMAT SETUP_SSM_PING SETUP_SEND_MODE SETUP_EC2_MODE SETUP_PARKING SETUP_RESTORE_RUNNING SETUP_SFN_START SETUP_SFN_LIST SETUP_SFN_POLLS SETUP_SFN_STATUS SETUP_SFN_OUTCOME SETUP_DATA_STATES SETUP_DATA_STATE_RAW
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
 jq -es 'map(select(index("start-session"))) | .[0] | last | fromjson | .command | length == 1 and (.[0] | test("^sudo /usr/bin/env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin TERM=xterm-256color /bin/bash --noprofile --norc /opt/agent-host/core/bin/agent-host-setup --request [a-f0-9]{32}$"))' "$AWS_CALLS"
 request=$(cat "$AWS_CALLS.request")
 jq -es --arg id "$request" 'map(select(index("send-command"))) | map(select(any(.[]; contains("--result " + $id)))) | length == 1' "$AWS_CALLS"
 ! rg 'start-instances' "$AWS_CALLS"
 [ "$AWS_PROFILE" = example ]
}

@test "stopped setup starts waits and propagates the interactive session result" {
 export SETUP_INSTANCE_STATE=stopped SETUP_SESSION_RC=130
 run python3 "$PTY" "$CLI" setup
 [ "$status" -eq 130 ]
 rg 'start-instances' "$AWS_CALLS"
 rg 'instance-running' "$AWS_CALLS"
}

@test "setup with volume parking restores through the state machine" {
 export SETUP_INSTANCE_STATE=stopped SETUP_PARKING=on
 run python3 "$PTY" "$CLI" setup
 [ "$status" -eq 0 ]
 ! rg 'start-instances' "$AWS_CALLS"
 rg 'start-execution' "$AWS_CALLS"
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

reset_calls() { rm -f "$AWS_CALLS" "$AWS_CALLS".request "$AWS_CALLS".kind "$AWS_CALLS".result "$AWS_CALLS".started; }

@test "missing preferences continue in legacy and v2 error formats" {
 for fmt in legacy v2; do
  export SETUP_AWS_ERROR_FORMAT=$fmt
  reset_calls
  run python3 "$PTY" "$CLI" setup
  [ "$status" -eq 0 ]
  jq -es 'map(select(index("start-session"))) | length == 1' "$AWS_CALLS"
  ! rg 'start-instances' "$AWS_CALLS"
 done
}

@test "unclassified preference errors fail closed in both formats without raw AWS text" {
 for fmt in legacy v2; do
  export SETUP_AWS_ERROR_FORMAT=$fmt
  for mode in denied expired network spoof spoof-multiline spoof-254-multiline bad-prefix invalid-rc wrong-operation doc-denied; do
   export SETUP_AWS_MODE=$mode
   reset_calls
   run python3 "$PTY" "$CLI" setup
   [ "$status" -eq 1 ]
   [ -s "$AWS_CALLS" ]
   ! rg 'describe-instances|start-instances|start-session|send-command' "$AWS_CALLS"
   [[ "$output" != *RAW_AWS_TEXT_726* ]]
   [[ "$output" != *'An error occurred'* ]]
   case "$mode" in
    denied | spoof) [[ "$output" == *'(AccessDeniedException)'* && "$output" == *'review the operator policy'* ]] ;;
    expired) [[ "$output" == *'(ExpiredTokenException)'* && "$output" == *'refresh AWS credentials'* ]] ;;
    network | spoof-multiline) [[ "$output" == *'unknown error, CLI exit 255'* ]] ;;
    bad-prefix | spoof-254-multiline | wrong-operation) [[ "$output" == *'unknown error, CLI exit 254'* ]] ;;
    invalid-rc) [[ "$output" == *'InvalidDocument, CLI exit 255'* ]] ;;
    doc-denied) [[ "$output" == *'cannot read the AWS interactive session document (AccessDeniedException)'* ]] ;;
   esac
  done
 done
}

@test "verified empty preferences continue but missing remote bundle requests explicit update" {
 export SETUP_AWS_MODE=missing
 run python3 "$PTY" "$CLI" setup
 [ "$status" -eq 1 ]
 [[ "$output" == *'deployed bundle lacks setup result protocol'* ]]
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

@test "transport zero propagates independently recorded remote failure pending and cancellation" {
 export SETUP_SESSION_RC=0 SETUP_SESSION_CANARY=1
 for code in 0 1 2 130; do
  export SETUP_REMOTE_RC=$code
  run python3 "$PTY" "$CLI" setup
  [ "$status" -eq "$code" ]
  [[ "$output" == *SETUP_FAKE_CODE_726* ]]
 done
 ! rg 'SETUP_FAKE_CODE_726|example.invalid/login' "$AWS_CALLS"
 jq -es '[.[] | select(index("start-session")) | last | fromjson | .command[0] | capture("--request (?<id>[a-f0-9]{32})$").id] | length == 4 and (unique | length == 4)' "$AWS_CALLS"
}

@test "missing corrupt mismatched unknown and unreadable remote results never count as success" {
 export SETUP_SESSION_RC=0
 for mode in missing corrupt wrong-run; do
  export SETUP_RESULT_MODE=$mode
  run python3 "$PTY" "$CLI" setup
  [ "$status" -eq 1 ]
  [[ "$output" == *'completion is unconfirmed'* ]]
  [[ "$output" != *'invalid result'* ]]
 done
 export SETUP_RESULT_MODE=valid SETUP_REMOTE_RC=255
 run python3 "$PTY" "$CLI" setup
 [ "$status" -eq 1 ]
 unset SETUP_REMOTE_RC
 for mode in result-denied result-read-fail; do
  export SETUP_AWS_MODE=$mode
  run python3 "$PTY" "$CLI" setup
  [ "$status" -eq 1 ]
  [[ "$output" == *'completion is unconfirmed'* ]]
 done
}

@test "transport failure cannot be hidden by a remote success record and old bundles stop before login" {
 export SETUP_SESSION_RC=7 SETUP_REMOTE_RC=0
 run python3 "$PTY" "$CLI" setup
 [ "$status" -eq 1 ]
 [[ "$output" == *'transport failed'* ]]
 unset SETUP_SESSION_RC
 export SETUP_AWS_MODE=old
 before=$(jq -s '[.[] | select(index("start-session"))] | length' "$AWS_CALLS")
 run python3 "$PTY" "$CLI" setup
 [ "$status" -eq 1 ]
 [[ "$output" == *'bundle lacks setup result protocol'* ]]
 after=$(jq -s '[.[] | select(index("start-session"))] | length' "$AWS_CALLS")
 [ "$before" = "$after" ]
}

@test "local interruption remains cancellation even if plugin and remote return zero" {
 export SETUP_SIGNAL_LOCAL=1 SETUP_SESSION_RC=0 SETUP_REMOTE_RC=0
 run python3 "$PTY" "$CLI" setup
 [ "$status" -eq 130 ]
}
