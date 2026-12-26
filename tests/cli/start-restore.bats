#!/usr/bin/env bats
# make up with volume parking (#61): the CLI starts or follows a restore on the
# state machine and never calls StartInstances while parking is deployed.
bats_require_minimum_version 1.5.0
setup() {
 REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
 TEST_TMP=$(mktemp -d)
 export AGENT_HOST_CONFIG="$TEST_TMP/config" AWS_CALLS="$TEST_TMP/calls"
 export INSTANCE_ID=i-fake AWS_PROFILE=example HEALTH_RETRIES=1 HEALTH_INTERVAL=0 SSM_ONLINE_TIMEOUT=5
 mkdir "$TEST_TMP/bin"
 cp "$REPO_ROOT/tests/fixtures/setup/aws" "$TEST_TMP/bin/aws"
 printf '#!/usr/bin/env bash\nexit 0\n' >"$TEST_TMP/bin/sleep"
 chmod +x "$TEST_TMP/bin/"*
 export PATH="$TEST_TMP/bin:$PATH"
 CLI="$REPO_ROOT/bin/agent-host"
 SM=arn:aws:states:us-east-1:123456789012:stateMachine:agent-host-parking
 unset SETUP_AWS_MODE SETUP_INSTANCE_STATE SETUP_SSM_PING SETUP_SEND_MODE SETUP_EC2_MODE SETUP_AWS_ERROR_FORMAT
 unset SETUP_PARKING SETUP_RESTORE_RUNNING SETUP_SFN_START SETUP_SFN_LIST SETUP_SFN_POLLS SETUP_SFN_STATUS SETUP_SFN_OUTCOME SETUP_DATA_STATES SETUP_DATA_STATE_RAW
}
teardown() { rm -rf "$TEST_TMP"; }

# Calls whose argv contains the exact word $1.
calls_with() { jq -c "select(index(\"$1\"))" "$AWS_CALLS"; }
count_calls() { calls_with "$1" | wc -l | tr -d ' '; }

@test "flag off: up starts the instance directly as before" {
 export SETUP_INSTANCE_STATE=stopped
 run "$CLI" up
 [ "$status" -eq 0 ]
 [[ "$output" == *'up in '* ]]
 rg 'start-instances' "$AWS_CALLS"
 run ! rg 'stepfunctions' "$AWS_CALLS"
 [ "$(head -1 "$AWS_CALLS" | jq -r 'index("get-parameters") != null')" = true ]
}

@test "flag on: up starts one restore and never calls StartInstances" {
 export SETUP_PARKING=on SETUP_INSTANCE_STATE=stopped
 run "$CLI" up
 [ "$status" -eq 0 ]
 [[ "$output" == *'restore: restore:creating'* ]]
 [[ "$output" == *'up in '* ]]
 run ! rg 'start-instances' "$AWS_CALLS"
 [ "$(count_calls start-execution)" -eq 1 ]
 call=$(calls_with start-execution)
 [ "$(jq -r '.[index("--state-machine-arn") + 1]' <<<"$call")" = "$SM" ]
 [ "$(jq -r '.[index("--input") + 1]' <<<"$call")" = '{"action":"restore","requested_by":"cli"}' ]
 jq -e '.[index("--name") + 1] | test("^restore-cli-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{4}$")' <<<"$call"
 first_list=$(jq -s 'map(index("list-executions") != null) | index(true)' "$AWS_CALLS")
 first_start=$(jq -s 'map(index("start-execution") != null) | index(true)' "$AWS_CALLS")
 [ "$first_list" -lt "$first_start" ]
}

@test "flag on: a stopping host is restored through the state machine too" {
 export SETUP_PARKING=on SETUP_INSTANCE_STATE=stopping
 run "$CLI" up
 [ "$status" -eq 0 ]
 run ! rg 'start-instances' "$AWS_CALLS"
 [ "$(count_calls start-execution)" -eq 1 ]
}

@test "flag on: a running restore is followed, not duplicated" {
 export SETUP_PARKING=on SETUP_INSTANCE_STATE=stopped SETUP_RESTORE_RUNNING=restore-control_app-20261226T100000Z-abcd
 run "$CLI" up
 [ "$status" -eq 0 ]
 run ! rg 'start-execution' "$AWS_CALLS"
 calls_with describe-execution | jq -e 'select(.[index("--execution-arn") + 1] | endswith(":restore-control_app-20261226T100000Z-abcd"))' >/dev/null
}

@test "already_in_progress follows the owner execution once" {
 export SETUP_PARKING=on SETUP_INSTANCE_STATE=stopped SETUP_SFN_OUTCOME=already_in_progress
 run "$CLI" up
 [ "$status" -eq 0 ]
 calls_with describe-execution | jq -e 'select(.[index("--execution-arn") + 1] | endswith(":restore-cli-owner"))' >/dev/null
 [[ "$output" == *'following the restore already in progress'* ]]
}

@test "the owner is followed one level only" {
 export SETUP_PARKING=on SETUP_INSTANCE_STATE=stopped SETUP_SFN_OUTCOME=already_in_progress SETUP_SFN_OWNER_OUTCOME=already_in_progress
 run "$CLI" up
 [ "$status" -eq 1 ]
 [[ "$output" == *'already in progress but its execution is unknown'* ]]
 calls_with describe-execution | jq -e 'select(.[index("--execution-arn") + 1] | endswith(":restore-cli-owner"))' >/dev/null
 run ! rg 'start-instances' "$AWS_CALLS"
}

@test "a failed restore reports phase and code and starts nothing" {
 export SETUP_PARKING=on SETUP_INSTANCE_STATE=stopped SETUP_SFN_STATUS=FAILED
 run "$CLI" up
 [ "$status" -eq 1 ]
 [[ "$output" == *'restore failed at restore:creating (create_failed)'* ]]
 [[ "$output" == *'volumes were left in place'* ]]
 run ! rg 'start-instances|send-command' "$AWS_CALLS"
}

@test "the restore timeout leaves the execution running" {
 export SETUP_PARKING=on SETUP_INSTANCE_STATE=stopped RESTORE_TIMEOUT=0 SETUP_SFN_POLLS=99
 run "$CLI" up
 [ "$status" -eq 1 ]
 [[ "$output" == *'still running after 0s'* ]]
 run ! rg 'stop-execution|start-instances' "$AWS_CALLS"
}

@test "unexpected outcomes stop without starting" {
 export SETUP_PARKING=on SETUP_INSTANCE_STATE=stopped
 for outcome in busy attached disabled noop; do
  rm -f "$AWS_CALLS" "$AWS_CALLS.polls" "$AWS_CALLS.started"
  export SETUP_SFN_OUTCOME=$outcome
  run "$CLI" up
  [ "$status" -eq 1 ]
  [[ "$output" == *"outcome $outcome"* ]]
  run ! rg 'start-instances|send-command' "$AWS_CALLS"
 done
}

@test "mode read failures fail closed before any start" {
 export SETUP_INSTANCE_STATE=stopped
 for mode in denied garbage on-no-arn on-bad-arn; do
  rm -f "$AWS_CALLS" "$AWS_CALLS.polls" "$AWS_CALLS.started"
  export SETUP_PARKING=$mode
  run "$CLI" up
  [ "$status" -eq 1 ]
  out=$output
  [[ "$out" != *RAW_AWS_TEXT_726* ]]
  if [[ "$mode" == denied ]]; then [[ "$out" == *'(AccessDeniedException)'* ]]; fi
  run ! rg 'start-instances|start-execution' "$AWS_CALLS"
 done
}

@test "the paused kill switch still restores through the state machine" {
 export SETUP_PARKING=paused SETUP_INSTANCE_STATE=stopped
 run "$CLI" up
 [ "$status" -eq 0 ]
 [ "$(count_calls start-execution)" -eq 1 ]
 run ! rg 'start-instances' "$AWS_CALLS"
}

@test "Step Functions errors stop without a direct start" {
 export SETUP_PARKING=on SETUP_INSTANCE_STATE=stopped
 for var in SETUP_SFN_START SETUP_SFN_LIST; do
  rm -f "$AWS_CALLS" "$AWS_CALLS.polls" "$AWS_CALLS.started"
  export "$var=denied"
  run "$CLI" up
  [ "$status" -eq 1 ]
  [[ "$output" != *RAW_AWS_TEXT_726* ]]
  run ! rg 'start-instances' "$AWS_CALLS"
  unset "$var"
 done
}

@test "a running host with parking skips the state machine" {
 export SETUP_PARKING=on SETUP_INSTANCE_STATE=running
 run "$CLI" up
 [ "$status" -eq 0 ]
 run ! rg 'start-execution|start-instances' "$AWS_CALLS"
}

@test "hostile DataState values are never printed" {
 export SETUP_PARKING=on SETUP_INSTANCE_STATE=stopped
 for raw in 'v=1 phase=$(touch x) progress=0' '<script>'; do
  rm -f "$AWS_CALLS" "$AWS_CALLS.polls" "$AWS_CALLS.started"
  export SETUP_DATA_STATE_RAW=$raw
  run "$CLI" up
  [ "$status" -eq 0 ]
  [[ "$output" != *touch* ]]
  [[ "$output" != *'<script>'* ]]
 done
}

@test "status shows the DataState phase" {
 export SETUP_PARKING=on SETUP_INSTANCE_STATE=stopped SETUP_DATA_STATES=parked
 run "$CLI" status
 [ "$status" -eq 0 ]
 [[ "$output" == *'data:     parked'* ]]
 unset SETUP_PARKING SETUP_DATA_STATES
 run "$CLI" status
 [ "$status" -eq 0 ]
 [[ "$output" != *'data:'* ]]
}
