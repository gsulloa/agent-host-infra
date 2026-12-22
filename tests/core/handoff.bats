#!/usr/bin/env bats
# Handoff helper of the host core. Real git in temporaries; no network, AWS or root.
bats_require_minimum_version 1.5.0
setup() {
 REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
 TEST_TMP=$(mktemp -d)
 LIB="$REPO_ROOT/host/core/lib/handoff.sh"
 ENTRY="$REPO_ROOT/host/core/bin/agent-host-handoff"
 export GIT_CONFIG_GLOBAL="$TEST_TMP/gitconfig" GIT_CONFIG_NOSYSTEM=1
 cat >"$GIT_CONFIG_GLOBAL" <<CFG
[url "file://$TEST_TMP/origin.git"]
	insteadOf = https://github.com/example/demo.git
[protocol "file"]
	allow = always
[user]
	name = Example
	email = example@example.invalid
[init]
	defaultBranch = main
CFG
 git init -q --bare "$TEST_TMP/origin.git"
 git init -q "$TEST_TMP/seed"
 git -C "$TEST_TMP/seed" commit -q --allow-empty -m base
 git -C "$TEST_TMP/seed" push -q "file://$TEST_TMP/origin.git" main
 git -C "$TEST_TMP/seed" switch -q -c feat/x
 git -C "$TEST_TMP/seed" commit -q --allow-empty -m one
 git -C "$TEST_TMP/seed" push -q "file://$TEST_TMP/origin.git" feat/x
 C1=$(git -C "$TEST_TMP/seed" rev-parse HEAD)
 DEST="$TEST_TMP/hm/worktrees/example/demo"
 mkdir -p "$TEST_TMP/hm/worktrees/example"
 git clone -q "file://$TEST_TMP/origin.git" "$DEST"
 git -C "$DEST" remote set-url origin https://github.com/example/demo.git
 export HOME_T="$TEST_TMP/hm"
}
teardown() { rm -rf "$TEST_TMP"; }

lib() { bash -c 'source "$1"; shift; "$@" 2>/dev/null' _ "$LIB" "$@"; }

@test "protocol reports the adapter capability" {
 mkdir -p "$TEST_TMP/rt/runtime"
 AGENT_HOST_RUNTIME_DIR="$TEST_TMP/rt" run "$ENTRY" --protocol
 [ "$status" -eq 0 ]
 [ "$output" = handoff-unsupported ]
 printf '#!/bin/sh\n' >"$TEST_TMP/rt/runtime/handoff.sh"
 chmod +x "$TEST_TMP/rt/runtime/handoff.sh"
 AGENT_HOST_RUNTIME_DIR="$TEST_TMP/rt" run "$ENTRY" --protocol
 [ "$status" -eq 0 ]
 [ "$output" = handoff-v1 ]
}

@test "run without root is refused before any effect" {
 [ "$(id -u)" -ne 0 ] || skip 'running as root'
 run ! "$ENTRY" --run --repo example/demo --branch feat/x --commit "$C1" --title t --brief-b64 aGk=
 [[ "$output" == 'handoff-error-v1 not-root' ]]
}

@test "unknown modes and arguments are usage errors" {
 run ! "$ENTRY"
 run ! "$ENTRY" --bogus
 run ! "$ENTRY" --protocol extra
}

@test "validation rejects hostile or malformed values" {
 local good="example/demo feat/x $C1 claude/opus t"
 run lib handoff_validate example/demo feat/x "$C1" claude/opus 'handoff feat/x'
 [ "$status" -eq 0 ]
 run lib handoff_validate example/demo feat/x "$C1" '' 'handoff feat/x'
 [ "$status" -eq 0 ]
 local bad_branch
 for bad_branch in -x a..b 'a b' 'x;id' '$(id)' feat/ a.lock 'a@{u}' a//b; do
  run ! lib handoff_validate example/demo "$bad_branch" "$C1" '' t
 done
 for bad in 'x;id' '$(id)' ../x 'a b/c' https://github.com/example/demo; do
  run ! lib handoff_validate "$bad" feat/x "$C1" '' t
 done
 for bad in abc "${C1:0:39}" "${C1}0" "${C1^^}"; do
  run ! lib handoff_validate example/demo feat/x "$bad" '' t
 done
 for bad in Claude 'a b' 'x/$(id)'; do
  run ! lib handoff_validate example/demo feat/x "$C1" "$bad" t
 done
 for bad in "it's" 'say "x"' '$(id)' ''; do
  run ! lib handoff_validate example/demo feat/x "$C1" '' "$bad"
 done
 [ ! -e "$TEST_TMP/marker" ]
 run ! lib handoff_validate example/demo 'x;touch marker' "$C1" '' t
 [ ! -e marker ]
 : "$good"
}

@test "prepare creates a missing branch with upstream" {
 run lib handoff_prepare_branch "$DEST" feat/x "$C1"
 [ "$status" -eq 0 ]
 [ -z "$output" ]
 [ "$(git -C "$DEST" rev-parse refs/heads/feat/x)" = "$C1" ]
 [ "$(git -C "$DEST" rev-parse --abbrev-ref feat/x@{upstream})" = origin/feat/x ]
}

@test "prepare fast-forwards a lagging local branch without touching the main worktree" {
 git -C "$DEST" branch feat/x "$(git -C "$DEST" rev-parse origin/main)"
 head_before=$(git -C "$DEST" rev-parse HEAD)
 run lib handoff_prepare_branch "$DEST" feat/x "$C1"
 [ "$status" -eq 0 ]
 [ "$(git -C "$DEST" rev-parse refs/heads/feat/x)" = "$C1" ]
 [ "$(git -C "$DEST" rev-parse HEAD)" = "$head_before" ]
 [ -z "$(git -C "$DEST" status --porcelain)" ]
}

@test "prepare keeps a branch already at the commit" {
 git -C "$DEST" fetch -q origin feat/x
 git -C "$DEST" branch feat/x "$C1"
 run lib handoff_prepare_branch "$DEST" feat/x "$C1"
 [ "$status" -eq 0 ]
}

@test "prepare refuses a diverged local branch and leaves it alone" {
 git -C "$DEST" switch -q -c feat/x origin/main
 git -C "$DEST" commit -q --allow-empty -m local-only
 git -C "$DEST" switch -q --detach
 local_sha=$(git -C "$DEST" rev-parse refs/heads/feat/x)
 run ! lib handoff_prepare_branch "$DEST" feat/x "$C1"
 [ "$output" = 'handoff-error-v1 branch-diverged' ]
 [ "$(git -C "$DEST" rev-parse refs/heads/feat/x)" = "$local_sha" ]
}

@test "prepare refuses branches in use by a worktree or the main checkout" {
 git -C "$DEST" worktree add -q "$TEST_TMP/wt" -b feat/x origin/main
 run ! lib handoff_prepare_branch "$DEST" feat/x "$C1"
 [ "$output" = 'handoff-error-v1 branch-in-use' ]
 run ! lib handoff_prepare_branch "$DEST" main "$(git -C "$DEST" rev-parse origin/main)"
 [ "$output" = 'handoff-error-v1 branch-in-use' ]
}

@test "prepare reports a branch missing on the remote and a moved commit" {
 run ! lib handoff_prepare_branch "$DEST" feat/none "$C1"
 [ "$output" = 'handoff-error-v1 branch-not-on-remote' ]
 run ! lib handoff_prepare_branch "$DEST" feat/x "$(git -C "$DEST" rev-parse origin/main)"
 [ "$output" = 'handoff-error-v1 commit-mismatch' ]
 [ -z "$(git -C "$DEST" for-each-ref refs/heads/feat)" ]
}

@test "ensure_clone returns an existing clone and rejects foreign origins" {
 run lib handoff_ensure_clone "$HOME_T" example/demo
 [ "$status" -eq 0 ]
 [ "$output" = "$DEST" ]
 git -C "$DEST" remote set-url origin https://github.com/other/x.git
 run ! lib handoff_ensure_clone "$HOME_T" example/demo
 [ "$output" = 'handoff-error-v1 foreign-origin' ]
}

@test "ensure_clone calls setup_clone only when the destination is missing" {
 rm -rf "$DEST"
 export TEST_TMP
 run bash -c '
  source "$1"
  setup_clone() { printf "%s\n" "$*" >>"$TEST_TMP/clone-args"; git clone -q "file://$TEST_TMP/origin.git" "$1/worktrees/$2"; git -C "$1/worktrees/$2" remote set-url origin https://github.com/example/demo.git; }
  export -f setup_clone
  handoff_ensure_clone "$2" example/demo' _ "$LIB" "$HOME_T"
 [ "$status" -eq 0 ]
 [ "$output" = "$DEST" ]
 [ "$(cat "$TEST_TMP/clone-args")" = "$HOME_T example/demo" ]
}

@test "ensure_clone reports clone failure and symlinked parents" {
 rm -rf "$DEST"
 run ! bash -c '
  source "$1"
  setup_clone() { return 1; }
  export -f setup_clone
  handoff_ensure_clone "$2" example/demo' _ "$LIB" "$HOME_T"
 [ "$output" = 'handoff-error-v1 clone-failed' ]
 rm -rf "$HOME_T/worktrees/example"
 mkdir "$TEST_TMP/elsewhere"
 ln -s "$TEST_TMP/elsewhere" "$HOME_T/worktrees/example"
 run ! lib handoff_ensure_clone "$HOME_T" example/demo
 [ "$output" = 'handoff-error-v1 unsafe-path' ]
 [ -z "$(ls -A "$TEST_TMP/elsewhere")" ]
}

@test "result accepts only well-formed ids" {
 run lib handoff_result ws_1 agent-2
 [ "$status" -eq 0 ]
 [ "$output" = 'handoff-result-v1 ws_1 agent-2' ]
 for bad in 'ws;rm' 'a b' '' '-x' '$(id)'; do
  run ! lib handoff_result "$bad" agent
  [ "$output" = 'handoff-error-v1 result-invalid' ]
  run ! lib handoff_result ws "$bad"
  [ "$output" = 'handoff-error-v1 result-invalid' ]
 done
}

@test "the entrypoint drops privileges with a clean environment and keeps the briefing off argv" {
 grep -q 'runuser -u agent -- env -i' "$ENTRY"
 grep -q 'PATH=/usr/local/bin:/usr/bin:/bin' "$ENTRY"
 grep -q 'timeout -k 10s 560' "$ENTRY"
 # The briefing may appear only as the stdin source (the printf line) and in
 # its own validation; never in the argument array or the runuser command.
 run ! grep -En '^[[:space:]]*(local -a )?args(\+)?=.*brief' "$ENTRY"
 block=$(awk '/printf .%s. "\$brief_b64"/ {found=1} found {print} /\|\| rc=\$\?/ {found=0}' "$ENTRY")
 [ -n "$block" ]
 [ "$(grep -c 'brief' <<<"$block")" -eq 1 ]
 grep -q "printf '%s' \"\$brief_b64\" | base64 -d" "$ENTRY"
}

@test "the helper never resets, stashes, cleans or forces" {
 for file in "$LIB" "$ENTRY"; do
  run ! grep -En '(reset|stash|clean|--force|push)' "$file"
 done
}
