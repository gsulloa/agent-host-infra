#!/usr/bin/env bats

setup() {
 REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
 TEST_TMP=$(mktemp -d)
 export AGENT_HOST_CONFIG="$TEST_TMP/config" AWS_CALLS="$TEST_TMP/calls"
 mkdir "$TEST_TMP/bin"
 cat > "$TEST_TMP/bin/aws" <<'FAKE'
#!/usr/bin/env python3
import json, os, sys
with open(os.environ['AWS_CALLS'], 'a') as f:
    f.write(json.dumps(sys.argv[1:]) + '\n')
if 'get-parameters' in sys.argv:
    print('{"Parameters":[],"InvalidParameters":["/agent-host/config/volume_parking","/agent-host/config/parking_state_machine_arn"]}')
elif os.environ.get('CLI_AWS_MODE') == 'health-fail':
    if 'describe-instances' in sys.argv:
        print('running')
    elif 'describe-instance-information' in sys.argv:
        print('Online')
    elif 'send-command' in sys.argv:
        print('command-id')
    elif 'Status' in sys.argv:
        print('Failed')
elif 'describe-instance-information' in sys.argv:
    print('Online')
elif 'describe-instances' in sys.argv:
    print(os.environ.get('CLI_INSTANCE_STATE', 'running'))
else:
    print('stopped')
FAKE
 cat > "$TEST_TMP/bin/sleep" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$CLI_SLEEP_CALLS"
FAKE
 chmod +x "$TEST_TMP/bin/aws" "$TEST_TMP/bin/sleep"
 export CLI_SLEEP_CALLS="$TEST_TMP/sleeps"
 unset CLI_AWS_MODE CLI_INSTANCE_STATE
 export PATH="$TEST_TMP/bin:$PATH"
 unset AWS_REGION INSTANCE_ID RUNTIME LOCAL_PORTS HOURLY_PRICE REMOTE_START_URL SSH_CONFIG_SNIPPET SSM_ONLINE_TIMEOUT HEALTH_RETRIES HEALTH_INTERVAL RESTORE_TIMEOUT RESTORE_POLL_INTERVAL
 CLI="$REPO_ROOT/bin/agent-host"
}

teardown() { rm -rf "$TEST_TMP"; }

assert_call() {
 jq -es --arg region "$1" --arg instance "$2" --arg port "$3" '
 all(.[]; .[0:2] == ["--region", $region]) and
 ([.[] | select(index("start-session"))] | length == 1) and
 ([.[] | select(index("start-session"))][0] | index($instance) != null
 and (last | fromjson | .localPortNumber == [$port]))' "$AWS_CALLS"
}

@test "CLI uses defaults without config" {
 export INSTANCE_ID=i-env
 run "$CLI" tunnel
 [ "$status" -eq 0 ]
 assert_call us-east-1 i-env 6767
}

@test "CLI reads region ports and instance from file" {
 printf 'AWS_REGION=eu-west-1\nINSTANCE_ID=i-file\nLOCAL_PORTS=8888,9999\n' > "$AGENT_HOST_CONFIG"
 run "$CLI" tunnel
 [ "$status" -eq 0 ]
 assert_call eu-west-1 i-file 8888
}

@test "explicit environment wins over file, including partial overrides" {
 printf 'AWS_REGION=eu-west-1\nINSTANCE_ID=i-file\nLOCAL_PORTS=8888\n' > "$AGENT_HOST_CONFIG"
 export AWS_REGION=eu-north-1 INSTANCE_ID=i-env LOCAL_PORTS=7777
 run "$CLI" tunnel
 [ "$status" -eq 0 ]
 assert_call eu-north-1 i-env 7777
 rm "$AWS_CALLS"
 unset INSTANCE_ID LOCAL_PORTS
 run "$CLI" tunnel
 [ "$status" -eq 0 ]
 assert_call eu-north-1 i-file 8888
}

@test "explicit empty required values use defaults or validation, not file" {
 printf 'AWS_REGION=eu-west-1\nINSTANCE_ID=i-file\nLOCAL_PORTS=8888\n' > "$AGENT_HOST_CONFIG"
 export AWS_REGION='' LOCAL_PORTS=''
 run "$CLI" tunnel
 [ "$status" -eq 0 ]
 assert_call us-east-1 i-file 6767
 export INSTANCE_ID=''
 run "$CLI" tunnel
 [ "$status" -ne 0 ]
 [[ "$output" == *'INSTANCE_ID is unset'* ]]
}

@test "positional tunnel port wins over all config" {
 printf 'INSTANCE_ID=i-file\nLOCAL_PORTS=8888\n' > "$AGENT_HOST_CONFIG"
 export LOCAL_PORTS=7777
 run "$CLI" tunnel 1234
 [ "$status" -eq 0 ]
 assert_call us-east-1 i-file 1234
}

@test "config stays literal and ignores unsafe and invalid keys" {
 cat > "$AGENT_HOST_CONFIG" <<'CONFIG'
# comment
invalid-key=bad
PATH=/unusable
HOME=/unusable
BASH_ENV=/unusable
AGENT_HOST_CONFIG=/unusable
INSTANCE_ID=i-file
SSH_CONFIG_SNIPPET=spaces = $(touch should-not-exist)
CONFIG
 cd "$TEST_TMP"
 run "$CLI" ssh
 [ "$status" -eq 0 ]
 [[ "$output" == *'spaces = $(touch should-not-exist)'* ]]
 [ ! -e should-not-exist ]
 export SSH_CONFIG_SNIPPET=''
 run "$CLI" ssh
 [ "$status" -eq 0 ]
 [[ "$output" == *'no ssh snippet cached'* ]]
}

@test "file timeouts configure start rather than preinitialized defaults" {
 printf 'INSTANCE_ID=i-file\nSSM_ONLINE_TIMEOUT=0\nHEALTH_RETRIES=0\nHEALTH_INTERVAL=0\n' > "$AGENT_HOST_CONFIG"
 export CLI_INSTANCE_STATE=stopped
 run timeout 3 "$CLI" start
 [ "$status" -ne 0 ]
 [[ "$output" == *'SSM did not become Online in time'* ]]
 [ "$(wc -l < "$AWS_CALLS" | tr -d ' ')" -eq 4 ]
 jq -es '.[0] | index("get-parameters") != null' "$AWS_CALLS"
}

@test "health timing file values and environment overrides reach polling loop" {
 printf 'INSTANCE_ID=i-file\nSSM_ONLINE_TIMEOUT=5\nHEALTH_RETRIES=2\nHEALTH_INTERVAL=7\n' > "$AGENT_HOST_CONFIG"
 export CLI_AWS_MODE=health-fail
 run timeout 5 "$CLI" start
 [ "$status" -eq 1 ]
 [[ "$output" == *'runtime health did not pass in time'* ]]
 [ "$(cat "$CLI_SLEEP_CALLS")" = $'7\n7' ]
 rm "$CLI_SLEEP_CALLS"
 export HEALTH_RETRIES=1 HEALTH_INTERVAL=9
 run timeout 5 "$CLI" start
 [ "$status" -eq 1 ]
 [ "$(cat "$CLI_SLEEP_CALLS")" = 9 ]
}

assert_rejected_before_aws() {
 [ "$status" -eq 1 ]
 [[ "$output" == *'must be a decimal integer'* ]]
 [ ! -e "$AWS_CALLS" ]
 [ ! -e "$CLI_SLEEP_CALLS" ]
 [ ! -e "$TEST_TMP/payload-marker" ]
}

@test "SSM timeout arithmetic payload is rejected literally from file and env" {
 local payload='BASH_VERSINFO[$(touch '"$TEST_TMP"'/payload-marker)0]*0'
 for source in file env; do
  printf 'INSTANCE_ID=i-file\nSSM_ONLINE_TIMEOUT=%s\n' "$payload" > "$AGENT_HOST_CONFIG"
  if [[ "$source" == env ]]; then
   export SSM_ONLINE_TIMEOUT="$payload"
  fi
  run timeout 3 "$CLI" start
  assert_rejected_before_aws
 done
}

@test "health retries arithmetic payload is rejected literally from file and env" {
 local payload='BASH_VERSINFO[$(touch '"$TEST_TMP"'/payload-marker)0]*0'
 export CLI_AWS_MODE=health-fail
 for source in file env; do
  printf 'INSTANCE_ID=i-file\nHEALTH_RETRIES=%s\n' "$payload" > "$AGENT_HOST_CONFIG"
  if [[ "$source" == env ]]; then
   export HEALTH_RETRIES="$payload"
  fi
  run timeout 3 "$CLI" start
  assert_rejected_before_aws
 done
}

@test "timing values reject invalid syntax and excessive ranges before AWS" {
 local key value max source
 for key in SSM_ONLINE_TIMEOUT HEALTH_RETRIES HEALTH_INTERVAL RESTORE_TIMEOUT RESTORE_POLL_INTERVAL; do
  case "$key" in
   SSM_ONLINE_TIMEOUT) max=86401 ;;
   HEALTH_RETRIES) max=1001 ;;
   HEALTH_INTERVAL) max=301 ;;
   RESTORE_TIMEOUT) max=86401 ;;
   RESTORE_POLL_INTERVAL) max=301 ;;
  esac
  for value in nope -1 1+1 1.5 999999999999999999999999 "$max"; do
   for source in file env; do
    printf 'INSTANCE_ID=i-file\n%s=%s\n' "$key" "$value" > "$AGENT_HOST_CONFIG"
    if [[ "$source" == env ]]; then
     export "$key=$value"
    fi
    run "$CLI" tunnel
    assert_rejected_before_aws
    unset "$key"
   done
  done
 done
}

@test "leading zero timings normalize to decimal with environment precedence" {
 printf 'INSTANCE_ID=i-file\nSSM_ONLINE_TIMEOUT=000008\nHEALTH_RETRIES=000002\nHEALTH_INTERVAL=000009\n' > "$AGENT_HOST_CONFIG"
 export CLI_AWS_MODE=health-fail
 run timeout 5 "$CLI" start
 [ "$status" -eq 1 ]
 [[ "$output" == *'runtime health did not pass in time'* ]]
 [ "$(cat "$CLI_SLEEP_CALLS")" = $'9\n9' ]
 rm "$CLI_SLEEP_CALLS"
 export SSM_ONLINE_TIMEOUT=000008 HEALTH_RETRIES=000001 HEALTH_INTERVAL=000008
 run timeout 5 "$CLI" start
 [ "$status" -eq 1 ]
 [ "$(cat "$CLI_SLEEP_CALLS")" = 8 ]
}

@test "explicit empty timings use defaults instead of invalid file values" {
 printf 'INSTANCE_ID=i-file\nSSM_ONLINE_TIMEOUT=invalid\nHEALTH_RETRIES=invalid\nHEALTH_INTERVAL=invalid\n' > "$AGENT_HOST_CONFIG"
 export SSM_ONLINE_TIMEOUT='' HEALTH_RETRIES='' HEALTH_INTERVAL=''
 run "$CLI" tunnel
 [ "$status" -eq 0 ]
 assert_call us-east-1 i-file 6767
}
