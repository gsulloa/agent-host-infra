#!/usr/bin/env bats
# make handoff / agent-host handoff: real git in temporaries, fake aws, no network.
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
 unset SETUP_AWS_MODE SETUP_INSTANCE_STATE SETUP_SSM_PING SETUP_SEND_MODE SETUP_EC2_MODE SETUP_AWS_ERROR_FORMAT SETUP_PARKING SETUP_RESTORE_RUNNING SETUP_SFN_START SETUP_SFN_LIST SETUP_SFN_POLLS SETUP_SFN_STATUS SETUP_SFN_OUTCOME SETUP_DATA_STATES SETUP_DATA_STATE_RAW
 unset SETUP_HANDOFF_CAP SETUP_HANDOFF_OUT SETUP_HANDOFF_STATUS
 unset AGENT_HOST_HANDOFF_REPO AGENT_HOST_HANDOFF_BRANCH AGENT_HOST_HANDOFF_BRIEF AGENT_HOST_HANDOFF_PROVIDER AGENT_HOST_HANDOFF_HOLD AGENT_HOST_HANDOFF_TITLE
 ORIGIN="$TEST_TMP/origin.git"
 export GIT_CONFIG_GLOBAL="$TEST_TMP/gitconfig" GIT_CONFIG_NOSYSTEM=1
 cat >"$GIT_CONFIG_GLOBAL" <<CFG
[url "file://$ORIGIN"]
	insteadOf = https://github.com/example/demo.git
[protocol "file"]
	allow = always
[user]
	name = Example
	email = example@example.invalid
[init]
	defaultBranch = main
CFG
 git init -q --bare "$ORIGIN"
 WORK="$TEST_TMP/work"
 git init -q "$WORK"
 git -C "$WORK" remote add origin https://github.com/example/demo.git
 git -C "$WORK" commit -q --allow-empty -m base
 git -C "$WORK" push -q origin main
 git -C "$WORK" fetch -q origin
 git -C "$WORK" remote set-head origin main
 git -C "$WORK" switch -q -c feat/demo
 echo change >"$WORK/file.txt"
 git -C "$WORK" add file.txt
 git -C "$WORK" commit -q -m work
 SHA=$(git -C "$WORK" rev-parse HEAD)
 BRIEF="$TEST_TMP/brief.md"
 printf 'Please finish the work.\nBRIEF_CANARY_36\n' >"$BRIEF"
}
teardown() { rm -rf "$TEST_TMP"; }

run_cli() { run "$CLI" handoff --repo-dir "$WORK" --brief "$BRIEF" "$@"; }
origin_refs() { git -C "$ORIGIN" for-each-ref; }
publish() { git -C "$WORK" push -q origin feat/demo; }
# Commands sent to the host, one per line (JSON strings decoded).
sent() { jq -r 'select(index("send-command")) | .[index("--parameters") + 1]' "$AWS_CALLS"; }
sent_run() { sent | grep -- '--run' | head -1; }

assert_untouched() {
 [ ! -e "$AWS_CALLS" ]
 [ "$(origin_refs)" = "$BEFORE_REFS" ]
 [[ "$output" != *BRIEF_CANARY_36* ]]
 [[ "$output" != *SECRET_CANARY_36* ]]
}

@test "invalid input never touches AWS or the remote" {
 BEFORE_REFS=$(origin_refs)
 printf '' >"$TEST_TMP/empty"
 printf '   \n\t\n' >"$TEST_TMP/blank"
 head -c 16385 /dev/zero | tr '\0' a >"$TEST_TMP/big"
 printf 'abc\0def BRIEF_CANARY_36' >"$TEST_TMP/nul"
 local kind
 for kind in aws private ghp ant; do
  case $kind in
  aws) body="key SECRET_CANARY_36 AKIA$(printf 'A%.0s' {1..16})" ;;
  private) body="-----BEGIN OPENSSH PRIVATE KEY----- SECRET_CANARY_36" ;;
  ghp) body="token SECRET_CANARY_36 ghp_$(printf 'a%.0s' {1..36})" ;;
  ant) body="token SECRET_CANARY_36 sk-ant-$(printf 'b%.0s' {1..30})" ;;
  esac
  printf '%s\n' "$body" >"$TEST_TMP/cred-$kind"
 done
 for file in "$TEST_TMP/missing" "$TEST_TMP/empty" "$TEST_TMP/blank" "$TEST_TMP/big" "$TEST_TMP/nul" \
  "$TEST_TMP"/cred-aws "$TEST_TMP"/cred-private "$TEST_TMP"/cred-ghp "$TEST_TMP"/cred-ant; do
  run "$CLI" handoff --repo-dir "$WORK" --brief "$file"
  [ "$status" -ne 0 ]
  assert_untouched
 done
 run "$CLI" handoff --repo-dir "$WORK"
 [ "$status" -ne 0 ]
 assert_untouched
 for branch in -x a..b 'a b' 'x;id' '$(id)' feat/ a.lock; do
  run_cli --branch "$branch"
  [ "$status" -ne 0 ]
  assert_untouched
 done
 for provider in Claude 'a b' 'x/$(id)'; do
  run_cli --provider "$provider"
  [ "$status" -ne 0 ]
  assert_untouched
 done
 for title in "it's" 'say "x"' '$(id)'; do
  run_cli --title "$title"
  [ "$status" -ne 0 ]
  assert_untouched
 done
 for hold in abc 30 25h 999999h 5s; do
  run_cli --hold "$hold"
  [ "$status" -ne 0 ]
  assert_untouched
 done
 run_cli --bogus
 [ "$status" -ne 0 ]
 assert_untouched
}

@test "unsupported origins are rejected before AWS" {
 BEFORE_REFS=$(origin_refs)
 for url in https://gitlab.com/a/b.git https://user@github.com/a/b.git https://github.com:443/a/b.git 'https://github.com/a/b.git?x=1'; do
  git -C "$WORK" remote set-url origin "$url"
  run_cli
  [ "$status" -ne 0 ]
  [[ "$output" == *'origin must be a GitHub repository'* ]]
  assert_untouched
 done
}

@test "a detached HEAD without --branch fails before AWS" {
 BEFORE_REFS=$(origin_refs)
 git -C "$WORK" switch -q --detach
 run_cli
 [ "$status" -ne 0 ]
 [[ "$output" == *'detached HEAD'* ]]
 assert_untouched
}

@test "the default branch is refused, with or without origin/HEAD" {
 BEFORE_REFS=$(origin_refs)
 run_cli --branch main
 [ "$status" -ne 0 ]
 [[ "$output" == *'not the default branch'* ]]
 assert_untouched
 git -C "$WORK" symbolic-ref --delete refs/remotes/origin/HEAD
 git -C "$WORK" branch master
 run_cli --branch master
 [ "$status" -ne 0 ]
 assert_untouched
}

@test "uncommitted or untracked changes fail before AWS and any push" {
 BEFORE_REFS=$(origin_refs)
 echo more >>"$WORK/file.txt"
 run_cli
 [ "$status" -ne 0 ]
 [[ "$output" == *commit* ]]
 assert_untouched
 git -C "$WORK" checkout -q -- file.txt
 echo new >"$WORK/untracked.txt"
 run_cli
 [ "$status" -ne 0 ]
 [[ "$output" == *commit* ]]
 assert_untouched
 rm "$WORK/untracked.txt"
 git -C "$WORK" branch feat/other
 git -C "$WORK" worktree add -q "$TEST_TMP/wt" feat/other
 echo dirty >>"$TEST_TMP/wt/file.txt"
 run_cli --branch feat/other
 [ "$status" -ne 0 ]
 [[ "$output" == *commit* ]]
 assert_untouched
}

@test "a rejected push fails without force and without AWS" {
 git clone -q "file://$ORIGIN" "$TEST_TMP/other"
 git -C "$TEST_TMP/other" switch -q -c feat/demo
 git -C "$TEST_TMP/other" commit -q --allow-empty -m divergent
 git -C "$TEST_TMP/other" push -q origin feat/demo
 BEFORE_REFS=$(origin_refs)
 run_cli
 [ "$status" -ne 0 ]
 [[ "$output" == *'never force-push'* ]]
 assert_untouched
}

@test "an already published branch is not pushed again" {
 publish
 printf '#!/bin/sh\nexit 1\n' >"$ORIGIN/hooks/pre-receive"
 chmod +x "$ORIGIN/hooks/pre-receive"
 run_cli
 [ "$status" -eq 0 ]
}

@test "handoff with volume parking restores through the state machine" {
 export SETUP_INSTANCE_STATE=stopped SETUP_PARKING=on
 run --separate-stderr "$CLI" handoff --repo-dir "$WORK" --brief "$BRIEF"
 [ "$status" -eq 0 ]
 run ! grep -q start-instances "$AWS_CALLS"
 [ "$(jq -c 'select(index("start-execution"))' "$AWS_CALLS" | wc -l | tr -d ' ')" -eq 1 ]
}

@test "stopped host: starts, probes, holds and hands off in order" {
 export SETUP_INSTANCE_STATE=stopped
 run --separate-stderr "$CLI" handoff --repo-dir "$WORK" --brief "$BRIEF"
 [ "$status" -eq 0 ]
 [ "$(git -C "$ORIGIN" rev-parse refs/heads/feat/demo)" = "$SHA" ]
 grep -q start-instances "$AWS_CALLS"
 cmds=()
 while IFS= read -r line; do cmds+=("$line"); done < <(sent)
 local health='' cap='' hold='' run_idx='' i
 for i in "${!cmds[@]}"; do
  case "${cmds[$i]}" in
  *health.sh*) [ -n "$health" ] || health=$i ;;
  *agent-host-handoff*--protocol*) cap=$i ;;
  *hold-until*)
   [ -z "$hold" ] || false
   hold=$i
   ;;
  *agent-host-handoff*--run*) run_idx=$i ;;
  esac
 done
 [ -n "$health" ]
 [ -n "$cap" ]
 [ -n "$hold" ]
 [ -n "$run_idx" ]
 [ "$health" -lt "$cap" ]
 [ "$cap" -lt "$hold" ]
 [ "$hold" -lt "$run_idx" ]
 cmd=$(sent_run)
 [[ "$cmd" == *"--repo 'example/demo'"* ]]
 [[ "$cmd" == *"--branch 'feat/demo'"* ]]
 [[ "$cmd" == *"--commit $SHA"* ]]
 [[ "$cmd" == *"--provider 'claude'"* ]]
 decoded=$(sed -E 's/.*--brief-b64 ([A-Za-z0-9+\/=]+).*/\1/' <<<"$cmd" |
  python3 -c 'import base64,sys; sys.stdout.write(base64.b64decode(sys.stdin.read()).decode())')
 [[ "$decoded" == "Handoff from the workstation: repository example/demo, branch feat/demo, commit $SHA."* ]]
 [[ "$decoded" == *BRIEF_CANARY_36* ]]
 [[ "$output" == *'workspace: ws_fake01'* ]]
 [[ "$output" == *'agent:     agent_fake01'* ]]
 [[ "$output" == *"example/demo feat/demo @ ${SHA:0:12}"* ]]
 [[ "$output" != *BRIEF_CANARY_36* ]]
 run ! grep -q 'connect.sh' "$AWS_CALLS"
}

@test "a running host is not started again" {
 run_cli
 [ "$status" -eq 0 ]
 run ! grep -q start-instances "$AWS_CALLS"
}

@test "hold defaults to four hours and honors flag, none and zero" {
 now=$(date +%s)
 run_cli
 [ "$status" -eq 0 ]
 epoch=$(sent | grep hold-until | grep -oE '[0-9]{10} \|' | grep -oE '[0-9]{10}')
 [ "$epoch" -ge $((now + 14400 - 120)) ]
 [ "$epoch" -le $((now + 14400 + 120)) ]
 [[ "$output" == *'hold:      until epoch'* ]]
 rm -f "$AWS_CALLS"*
 run_cli --hold 2h
 [ "$status" -eq 0 ]
 epoch=$(sent | grep hold-until | grep -oE '[0-9]{10} \|' | grep -oE '[0-9]{10}')
 [ "$epoch" -ge $((now + 7200 - 120)) ]
 [ "$epoch" -le $((now + 7200 + 120)) ]
 for value in none 0; do
  rm -f "$AWS_CALLS"*
  run_cli --hold "$value"
  [ "$status" -eq 0 ]
  [ -z "$(sent | grep hold-until || true)" ]
  [[ "$output" == *'hold:      none'* ]]
 done
}

@test "environment variables apply and flags win" {
 export AGENT_HOST_HANDOFF_PROVIDER=codex
 run_cli
 [ "$status" -eq 0 ]
 [[ "$(sent_run)" == *"--provider 'codex'"* ]]
 rm -f "$AWS_CALLS"*
 run_cli --provider claude/opus
 [ "$status" -eq 0 ]
 [[ "$(sent_run)" == *"--provider 'claude/opus'"* ]]
}

@test "a host without the helper or adapter stops before sending work" {
 export SETUP_HANDOFF_CAP=handoff-missing
 run_cli
 [ "$status" -ne 0 ]
 [[ "$output" == *'lacks the handoff helper'* ]]
 [ -z "$(sent_run)" ]
 [ -z "$(sent | grep hold-until || true)" ]
 export SETUP_HANDOFF_CAP=handoff-unsupported RUNTIME=example-runtime
 rm -f "$AWS_CALLS"*
 run_cli
 [ "$status" -ne 0 ]
 [[ "$output" == *'runtime example-runtime has no handoff adapter'* ]]
 [ -z "$(sent_run)" ]
 export SETUP_HANDOFF_CAP=surprise
 run_cli
 [ "$status" -ne 0 ]
 [[ "$output" == *'unknown handoff protocol'* ]]
}

@test "remote errors map to fixed messages and keep the hold notice" {
 export SETUP_HANDOFF_STATUS=Failed
 SETUP_HANDOFF_OUT='handoff-error-v1 branch-in-use' run_cli
 [ "$status" -ne 0 ]
 [[ "$output" == *'archive that workspace'* ]]
 [[ "$output" == *"make down"* ]]
 SETUP_HANDOFF_OUT='handoff-error-v1 agent-failed ws_fake01' run_cli
 [[ "$output" == *ws_fake01* ]]
 [[ "$output" == *'without an agent'* ]]
 SETUP_HANDOFF_OUT='handoff-error-v1 brand-new-code' run_cli
 [ "$status" -ne 0 ]
 [[ "$output" == *'remote error (unknown)'* ]]
 SETUP_HANDOFF_OUT='handoff-error-v1 $(id)' run_cli
 [ "$status" -ne 0 ]
 [[ "$output" == *'missing or invalid'* ]]
 SETUP_HANDOFF_OUT='RAW_HOST_TEXT_36 something broke' run_cli
 [ "$status" -ne 0 ]
 [[ "$output" == *'missing or invalid'* ]]
 [[ "$output" != *RAW_HOST_TEXT_36* ]]
 [[ "$output" == *"make down"* ]]
}

@test "a failed run with a success-looking line is still a failure" {
 export SETUP_HANDOFF_STATUS=Failed
 SETUP_HANDOFF_OUT='handoff-result-v1 ws_fake01 agent_fake01' run_cli
 [ "$status" -ne 0 ]
}

@test "result lines with invalid ids are rejected" {
 SETUP_HANDOFF_OUT='handoff-result-v1 ws;rm agent' run_cli
 [ "$status" -ne 0 ]
 [[ "$output" == *invalid* ]]
}

@test "a stopping host fails without starting it or sending commands" {
 export SETUP_INSTANCE_STATE=stopping
 publish
 run_cli
 [ "$status" -ne 0 ]
 [[ "$output" == *'is stopping'* ]]
 run ! grep -qE 'start-instances|send-command' "$AWS_CALLS"
}

@test "usage lists handoff" {
 run "$CLI" --help
 [[ "$output" == *handoff* ]]
 run "$CLI" handoff --help
 [ "$status" -eq 0 ]
 [[ "$output" == *handoff* ]]
}

@test "make passes values through the environment, never the shell" {
 BEFORE_REFS=$(origin_refs)
 run make -s -C "$REPO_ROOT" handoff REPO="$WORK" BRIEF="$BRIEF" BRANCH="x\"; touch \"$TEST_TMP/pwned\"; \""
 [ "$status" -ne 0 ]
 [ ! -e "$TEST_TMP/pwned" ]
 assert_untouched
 run make -s -C "$REPO_ROOT" handoff REPO="$WORK" BRANCH=feat/demo BRIEF="$BRIEF" HOLD=0
 [ "$status" -eq 0 ]
 [[ "$output" == *'workspace: ws_fake01'* ]]
 [[ "$output" == *'hold:      none'* ]]
 AGENT_HOST_HANDOFF_REPO="$WORK" AGENT_HOST_HANDOFF_BRANCH=feat/demo AGENT_HOST_HANDOFF_BRIEF="$BRIEF" run make -s -C "$REPO_ROOT" handoff
 [ "$status" -eq 0 ]
 [[ "$output" == *'workspace: ws_fake01'* ]]
}
