#!/usr/bin/env bats
# SSM-backed commands must fail fast on a stopped host and never leak AWS text.
setup() {
 REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
 TEST_TMP=$(mktemp -d)
 export AGENT_HOST_CONFIG="$TEST_TMP/config" AWS_CALLS="$TEST_TMP/calls"
 export INSTANCE_ID=i-fake AWS_PROFILE=example HEALTH_RETRIES=1 HEALTH_INTERVAL=0 SSM_ONLINE_TIMEOUT=5
 mkdir "$TEST_TMP/bin"
 cp "$REPO_ROOT/tests/fixtures/setup/aws" "$TEST_TMP/bin/aws"
 printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_TMP/bin/sleep"
 chmod +x "$TEST_TMP/bin/"*
 export PATH="$TEST_TMP/bin:$PATH"
 CLI="$REPO_ROOT/bin/agent-host"
 unset SETUP_AWS_MODE SETUP_INSTANCE_STATE SETUP_SESSION_RC SETUP_REMOTE_RC SETUP_RESULT_MODE SETUP_SESSION_CANARY SETUP_SIGNAL_LOCAL SETUP_AWS_ERROR_FORMAT SETUP_SSM_PING SETUP_SEND_MODE SETUP_EC2_MODE SETUP_PARKING SETUP_RESTORE_RUNNING SETUP_SFN_START SETUP_SFN_LIST SETUP_SFN_POLLS SETUP_SFN_STATUS SETUP_SFN_OUTCOME SETUP_DATA_STATES SETUP_DATA_STATE_RAW
}
teardown() { rm -rf "$TEST_TMP"; }

reset_calls() { rm -f "$AWS_CALLS" "$AWS_CALLS".polls "$AWS_CALLS".request "$AWS_CALLS".kind "$AWS_CALLS".result "$AWS_CALLS".started; }

no_host_calls() { ! rg 'send-command|start-session|start-instances' "$AWS_CALLS"; }

@test "stopped stopping or pending hosts stop every SSM command before any host call" {
 for state in stopped stopping pending; do
  export SETUP_INSTANCE_STATE=$state
  for args in provision "hold 1h" logs "logs runtime --follow" connect "connect --info" ssh tunnel; do
   reset_calls
   run "$CLI" $args
   [ "$status" -eq 1 ]
   [[ "$output" == *"run 'make up' first"* ]]
   rg 'describe-instances' "$AWS_CALLS"
   no_host_calls
  done
 done
}

@test "running host with SSM not Online is rejected" {
 export SETUP_INSTANCE_STATE=running
 for ping in ConnectionLost None; do
  export SETUP_SSM_PING=$ping
  reset_calls
  run "$CLI" provision
  [ "$status" -eq 1 ]
  [[ "$output" == *'not Online'* ]]
  [[ "$output" == *"run 'make up' first"* ]]
  no_host_calls
 done
}

@test "nonconforming instance state is shown as unknown" {
 export SETUP_INSTANCE_STATE='bad state;$(x)'
 run "$CLI" provision
 [ "$status" -eq 1 ]
 [[ "$output" == *'is unknown'* ]]
 [[ "$output" != *'bad state'* ]]
 no_host_calls
}

@test "describe-instances denial reports only the error class in both formats" {
 export SETUP_EC2_MODE=denied
 for fmt in legacy v2; do
  export SETUP_AWS_ERROR_FORMAT=$fmt
  run "$CLI" provision
  [ "$status" -eq 1 ]
  [[ "$output" == *'could not read instance state (UnauthorizedOperation)'* ]]
  [[ "$output" != *RAW_AWS_TEXT_726* ]]
 done
}

@test "provision on a running online host sends exactly one command" {
 run "$CLI" provision
 [ "$status" -eq 0 ]
 jq -es '[.[] | select(index("send-command"))] | length == 1 and (.[0] | any(.[]; contains("agent-host-provision")))' "$AWS_CALLS"
 ! rg 'start-instances' "$AWS_CALLS"
}

@test "ssh tunnel connect and followed logs open exactly one session when online" {
 for args in ssh tunnel connect "logs runtime --follow"; do
  reset_calls
  run "$CLI" $args
  [ "$status" -eq 0 ]
  jq -es '[.[] | select(index("start-session"))] | length == 1' "$AWS_CALLS"
 done
}

@test "send-command race reports InvalidInstanceId without raw AWS text" {
 export SETUP_SEND_MODE=invalid-instance
 for fmt in legacy v2; do
  export SETUP_AWS_ERROR_FORMAT=$fmt
  for args in provision "hold 1h" logs "connect --info"; do
   run "$CLI" $args
   [ "$status" -eq 1 ]
   [[ "$output" == *'send-command failed (InvalidInstanceId)'* ]]
   [[ "$output" == *"run 'make up' first"* ]]
   [[ "$output" != *RAW_AWS_TEXT_726* ]]
   [[ "$output" != *'Instances not in a valid state'* ]]
  done
 done
}

@test "invalid arguments never touch AWS" {
 export SETUP_INSTANCE_STATE=stopped
 for args in hold "hold abc" "logs bogus"; do
  reset_calls
  run "$CLI" $args
  [ "$status" -eq 1 ]
  [ ! -e "$AWS_CALLS" ]
 done
}

@test "stop on a stopped host still continues after the silent pre-stop failure" {
 export SETUP_INSTANCE_STATE=stopped
 run "$CLI" stop
 [ "$status" -eq 0 ]
 [[ "$output" == *'pre-stop failed; continuing'* ]]
 [[ "$output" == *'stopped i-fake'* ]]
 [[ "$output" != *RAW_AWS_TEXT_726* ]]
}

@test "up on a stopped host starts it with a single prior state check" {
 export SETUP_INSTANCE_STATE=stopped
 run "$CLI" up
 [ "$status" -eq 0 ]
 rg 'start-instances' "$AWS_CALLS"
 jq -es '[.[] | select(index("describe-instances"))] | length == 1' "$AWS_CALLS"
}

@test "status on a stopped host reports state without host calls" {
 export SETUP_INSTANCE_STATE=stopped
 run "$CLI" status
 [ "$status" -eq 0 ]
 [[ "$output" == *'state:    stopped'* ]]
 ! rg 'send-command' "$AWS_CALLS"
}
