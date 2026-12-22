#!/usr/bin/env bats
# Agents pipeline and openspec installers. Fakes only: no network, AWS or npm.
bats_require_minimum_version 1.5.0
setup() {
 REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
 TEST_TMP=$(mktemp -d)
 FIXTURE="$REPO_ROOT/tests/fixtures/pipeline"
 export PIPELINE_LIB="$REPO_ROOT/host/core/lib/pipeline.sh"
 ENTRY="$REPO_ROOT/host/core/bin/agent-host-pipeline"
 INSTALL_OPENSPEC="$REPO_ROOT/host/agents/openspec/install.sh"
 export HOME="$TEST_TMP/home" PIPELINE_CALLS="$TEST_TMP/calls" PIPELINE_STATE="$TEST_TMP/state"
 export PIPELINE_REAL_GIT="$(command -v git)" PIPELINE_UPSTREAM="$TEST_TMP/upstream"
 mkdir -p "$HOME" "$TEST_TMP/bin" "$TEST_TMP/rootbin" "$PIPELINE_STATE" "$TEST_TMP/etc"
 : > "$PIPELINE_CALLS"
 for tool in gh git node flock; do cp "$FIXTURE/tool" "$TEST_TMP/bin/$tool"; done
 for tool in id getent mountpoint runuser timeout npm openspec; do cp "$FIXTURE/tool" "$TEST_TMP/rootbin/$tool"; done
 export PATH="$TEST_TMP/bin:$PATH"
 cp -R "$FIXTURE/repo-template" "$PIPELINE_UPSTREAM"
 "$PIPELINE_REAL_GIT" -C "$PIPELINE_UPSTREAM" init -q -b master
 "$PIPELINE_REAL_GIT" -C "$PIPELINE_UPSTREAM" add -A
 "$PIPELINE_REAL_GIT" -C "$PIPELINE_UPSTREAM" -c user.name=t -c user.email=t@example.invalid commit -qm init
 read -r PIPELINE_HOME_DIRNAME PIPELINE_ENV_HOME PIPELINE_ENV_REMOTE < <(bash -c 'source "$1"; printf "%s %s %s\n" "$PIPELINE_HOME_DIRNAME" "$PIPELINE_ENV_HOME" "$PIPELINE_ENV_REMOTE"' _ "$PIPELINE_LIB")
 export PIPELINE_HOME_DIRNAME PIPELINE_ENV_HOME PIPELINE_ENV_REMOTE
 PHOME="$HOME/$PIPELINE_HOME_DIRNAME"
 export AGENTS_PIPELINE_REPO=example/agents-pipeline
 CANONICAL=https://github.com/example/agents-pipeline.git
 unset PIPELINE_GH_AUTH PIPELINE_CLONE_RC PIPELINE_PULL_RC PIPELINE_BRIEF_RC PIPELINE_BOOTSTRAP_SSH PIPELINE_BOOTSTRAP_RC PIPELINE_BOOTSTRAP_BLOCK
 unset PIPELINE_NODE_VERSION PIPELINE_FAKE_UID PIPELINE_MOUNTED PIPELINE_TIMEOUT_RC PIPELINE_RUNUSER_RC PIPELINE_NPM_INSTALL_AS
 unset GH_TOKEN GITHUB_TOKEN OPENSPEC_VERSION
}
teardown() {
 [[ -z "${HOLDER:-}" ]] || kill "$HOLDER" 2>/dev/null || true
 rm -rf "$TEST_TMP"
}

run_pipeline() {
 run bash -c 'source "$PIPELINE_LIB"; pipeline_git_env; pipeline_prereqs || exit $?; pipeline_install "$HOME"'
}
call_count() { jq -s --arg tool "$1" '[.[] | select(.tool == $tool)] | length' "$PIPELINE_CALLS"; }
git_count() { jq -s --arg verb "$1" '[.[] | select(.tool == "git" and (.args | index($verb)) != null)] | length' "$PIPELINE_CALLS"; }
clone_count() { jq -s '[.[] | select(.tool == "gh" and .args[0] == "repo")] | length' "$PIPELINE_CALLS"; }
origin_of() { "$PIPELINE_REAL_GIT" -C "$PHOME/repo" config --get remote.origin.url; }

@test "clean install clones with gh over HTTPS and runs bootstrap as the user with a bounded Git environment" {
 export GH_TOKEN=FAKE_ENV_TOKEN GITHUB_TOKEN=FAKE_ENV_TOKEN
 run_pipeline
 [ "$status" -eq 0 ]
 [[ "$output" == *'1.0.0 activo'* ]]
 [[ "$output" != *FAKE_TOKEN_MARKER* ]]
 [ "$(clone_count)" -eq 1 ]
 jq -es --arg phome "$PHOME" '[.[] | select(.tool == "gh" and .args[0] == "repo")][0] | .args[2] == "example/agents-pipeline" and (.args[3] | (startswith($phome + "/.repo-clone.") and endswith("/repo"))) and .gh_token == false and .protocol == "https" and .ssh == "/bin/false" and .config.GIT_CONFIG_VALUE_0 == "git@github.com:" and .config.GIT_CONFIG_VALUE_1 == "ssh://git@github.com/" and .config.GIT_CONFIG_KEY_0 == "url.https://github.com/.insteadOf"' "$PIPELINE_CALLS"
 [ -d "$PHOME/repo/.git" ]
 [ -z "$(ls -A "$PHOME" | grep '^\.repo-clone')" ]
 [ "$(call_count bootstrap)" -eq 1 ]
 jq -es --arg remote "$CANONICAL" --arg home "$HOME" --arg phome "$PHOME" '[.[] | select(.tool == "bootstrap")][0] | .remote == $remote and .pipeline_home == $phome and .origin == $remote and .protocol == "https" and .ssh == "/bin/false" and .gh_token == false and .cwd == $home' "$PIPELINE_CALLS"
 jq -es '[.[] | select(.tool == "node" and (.args | index("brief")) != null)] | length == 0' "$PIPELINE_CALLS"
 jq -es '[.[] | select(.tool == "node" and .args[-1] == "version")] | length == 1' "$PIPELINE_CALLS"
 jq -es '[.[] | select(.tool == "lockcheck")] | length == 1 and all(.[]; .leaked == [])' "$PIPELINE_CALLS"
 [ ! -e "$HOME/.gitconfig" ]
}

@test "a second run only refreshes with a fast-forward pull and re-runs bootstrap" {
 run_pipeline
 [ "$status" -eq 0 ]
 run_pipeline
 [ "$status" -eq 0 ]
 [ "$(clone_count)" -eq 1 ]
 [ "$(git_count pull)" -eq 1 ]
 jq -es '[.[] | select(.tool == "git" and (.args | index("pull")) != null)][0].args | index("--ff-only") != null' "$PIPELINE_CALLS"
 [ "$(call_count bootstrap)" -eq 2 ]
}

@test "SSH is never used and SSH or legacy origins are normalised to HTTPS before bootstrap" {
 run_pipeline
 [ "$status" -eq 0 ]
 for origin in git@github.com:example/agents-pipeline.git https://github.com/example/agents-pipeline ssh://git@github.com/example/agents-pipeline; do
  "$PIPELINE_REAL_GIT" -C "$PHOME/repo" remote set-url origin "$origin"
  run_pipeline
  [ "$status" -eq 0 ]
  [ "$(origin_of)" = "$CANONICAL" ]
  [ "$(jq -s '[.[] | select(.tool == "bootstrap")] | last | .origin' "$PIPELINE_CALLS")" = "\"$CANONICAL\"" ]
 done
 [ -z "$(jq -r 'select(.tool == "gh" or .tool == "git") | .args[] | select(test("git@github.com|ssh://"))' "$PIPELINE_CALLS")" ]
 # A bootstrap that moves origin back to SSH is undone by the post-check.
 export PIPELINE_BOOTSTRAP_SSH=1
 run_pipeline
 [ "$status" -eq 0 ]
 [[ "$output" == *'origin restaurado a HTTPS'* ]]
 [ "$(origin_of)" = "$CANONICAL" ]
}

@test "foreign origins and origins with credentials are kept and never bootstrapped" {
 run_pipeline
 [ "$status" -eq 0 ]
 for origin in https://github.com/other/agents-pipeline.git https://github.com/former-owner/agents-pipeline.git https://user:tok-SECRET@github.com/example/agents-pipeline.git https://github.com/example/agents-pipeline.git?x=1; do
  "$PIPELINE_REAL_GIT" -C "$PHOME/repo" remote set-url origin "$origin"
  run_pipeline
  [ "$status" -eq 1 ]
  [[ "$output" == *'origin ajeno'* ]]
  [[ "$output" != *tok-SECRET* ]]
  [ "$(origin_of)" = "$origin" ]
  [ "$(call_count bootstrap)" -eq 1 ]
 done
}

@test "missing gh session, old Node or an unconfigured pipeline skip without side effects or leaking gh output" {
 export PIPELINE_GH_AUTH=absent
 run_pipeline
 [ "$status" -eq 3 ]
 [[ "$output" == *'make setup'* ]]
 [[ "$output" != *FAKE_TOKEN_MARKER* ]]
 unset PIPELINE_GH_AUTH
 PIPELINE_NODE_VERSION=v18.19.0 run_pipeline
 [ "$status" -eq 3 ]
 AGENTS_PIPELINE_REPO= run_pipeline
 [ "$status" -eq 3 ]
 [[ "$output" == *'no configurado'* ]]
 [ "$(clone_count)" -eq 0 ]
 [ "$(call_count bootstrap)" -eq 0 ]
 [ ! -e "$PHOME" ]
}

@test "a failed clone leaves no repo or temporary directory" {
 export PIPELINE_CLONE_RC=1
 run_pipeline
 [ "$status" -eq 1 ]
 [ ! -e "$PHOME/repo" ]
 [ -z "$(ls -A "$PHOME" | grep -v "^.agent-host-refresh.lock$")" ]
 [ "$(call_count bootstrap)" -eq 0 ]
}

@test "dirty trees and non fast-forward pulls warn and continue without destructive Git" {
 run_pipeline
 [ "$status" -eq 0 ]
 printf 'local edit\n' >> "$PHOME/repo/bin/bootstrap.sh"
 run_pipeline
 [ "$status" -eq 0 ]
 [[ "$output" == *'cambios locales'* ]]
 [ "$(git_count pull)" -eq 0 ]
 [ "$(call_count bootstrap)" -eq 2 ]
 "$PIPELINE_REAL_GIT" -C "$PHOME/repo" checkout -q -- bin/bootstrap.sh
 export PIPELINE_PULL_RC=1
 run_pipeline
 [ "$status" -eq 0 ]
 [[ "$output" == *'pull omitido'* ]]
 [ "$(call_count bootstrap)" -eq 3 ]
 for verb in reset stash checkout clean; do [ "$(git_count $verb)" -eq 0 ]; done
}

@test "a failing or mismatching version verification fails the install" {
 export PIPELINE_VERSION_RC=1
 run_pipeline
 [ "$status" -eq 1 ]
 [[ "$output" == *'agents-pipeline version'* ]]
 unset PIPELINE_VERSION_RC
 export PIPELINE_VERSION_OUT=9.9.9
 run_pipeline
 [ "$status" -eq 1 ]
}

@test "brief pipeline outside a consumer repo is BLOCKED, so the install must not rely on it" {
 cd "$HOME"
 run node "$HOME/x/bin/agents-pipeline.mjs" brief pipeline
 [ "$status" -eq 2 ]
 [[ "$output" == *'BLOCKED'*'not inside a git repository'* ]]
}

@test "inner timeouts add up to less than the outer limit" {
 run bash -c 'source "$PIPELINE_LIB"
  total=$((PIPELINE_T_AUTH + PIPELINE_T_CLONE + PIPELINE_T_BOOTSTRAP + PIPELINE_T_VERIFY))
  echo "$total"; ((total < 600))'
 [ "$status" -eq 0 ]
}

@test "a termination signal stops the running child instead of leaving it behind" {
 bash -c 'source "$PIPELINE_LIB"; _pipeline_run 60 sleep 47.5' &
 runner=$!
 for _ in $(seq 50); do pgrep -f "sleep 47.5" >/dev/null && break; sleep 0.1; done
 pgrep -f "sleep 47.5" >/dev/null
 kill -TERM "$runner"
 rc=0; wait "$runner" || rc=$?
 [ "$rc" -eq 130 ]
 sleep 0.3
 ! pgrep -f "sleep 47.5" >/dev/null
}

@test "symlinked pipeline paths are refused before anything is written outside HOME" {
 mkdir "$TEST_TMP/outside"
 ln -s "$TEST_TMP/outside" "$PHOME"
 run_pipeline
 [ "$status" -eq 1 ]
 [ -z "$(ls -A "$TEST_TMP/outside")" ]
 rm "$PHOME"
 mkdir "$PHOME"
 ln -s "$TEST_TMP/outside" "$PHOME/repo"
 run_pipeline
 [ "$status" -eq 1 ]
 [ -z "$(ls -A "$TEST_TMP/outside")" ]
 [ "$(clone_count)" -eq 0 ]
}

@test "a refresh already holding the lock is skipped without effects" {
 mkdir -p "$PHOME"
 python3 -c 'import fcntl, sys, time
f = open(sys.argv[1], "w")
fcntl.flock(f, fcntl.LOCK_EX)
print("held", flush=True)
time.sleep(60)' "$PHOME/.agent-host-refresh.lock" > "$TEST_TMP/held" 2>&1 3>&- &
 HOLDER=$!
 for _ in $(seq 50); do grep -q held "$TEST_TMP/held" && break; sleep 0.1; done
 run_pipeline
 [ "$status" -eq 3 ]
 [[ "$output" == *'en curso'* ]]
 [ "$(clone_count)" -eq 0 ]
 [ "$(call_count bootstrap)" -eq 0 ]
}

@test "provision entrypoint drops to agent with a clean environment and a bounded timeout" {
 printf 'AGENTS_PIPELINE_REPO=example/agents-pipeline\n' > "$TEST_TMP/etc/versions.env"
 export PATH="$TEST_TMP/rootbin:$PATH" PIPELINE_FAKE_UID=0 AGENT_HOST_ETC="$TEST_TMP/etc"
 export GH_TOKEN=FAKE_ENV_TOKEN AWS_PROFILE=FAKE_PROFILE BASH_ENV=/tmp/FAKE_BASH_ENV
 run "$ENTRY" --provision
 [ "$status" -eq 0 ]
 jq -es --arg entry "$ENTRY" '
  [.[] | select(.tool == "timeout")][0].args[0:4] == ["-k", "10s", "600", "runuser"] and
  ([.[] | select(.tool == "runuser")][0].args) as $a |
  $a[0:5] == ["-u", "agent", "--", "env", "-i"] and
  ($a | index("HOME=/home/agent")) != null and
  ($a | index("PATH=/usr/local/bin:/usr/bin:/bin")) != null and
  ($a | map(select(test("^(GH_TOKEN|AWS_PROFILE|BASH_ENV)="))) | length) == 0 and
  $a[-5:] == ["/bin/bash", "--noprofile", "--norc", ($entry | sub("/agent-host-pipeline$"; "") + "/agent-host-pipeline"), "--user"]' "$PIPELINE_CALLS"
}

@test "provision entrypoint skips an unmounted home, maps timeouts to failure and rejects bad usage" {
 printf 'AGENTS_PIPELINE_REPO=example/agents-pipeline\n' > "$TEST_TMP/etc/versions.env"
 export PATH="$TEST_TMP/rootbin:$PATH" PIPELINE_FAKE_UID=0 AGENT_HOST_ETC="$TEST_TMP/etc"
 PIPELINE_MOUNTED=0 run "$ENTRY" --provision
 [ "$status" -eq 3 ]
 [ "$(call_count runuser)" -eq 0 ]
 PIPELINE_TIMEOUT_RC=124 run "$ENTRY" --provision
 [ "$status" -eq 1 ]
 [[ "$output" == *'timed out'* ]]
 printf 'AGENTS_PIPELINE_REPO=\n' > "$TEST_TMP/etc/versions.env"
 run "$ENTRY" --provision
 [ "$status" -eq 3 ]
 run "$ENTRY"
 [ "$status" -eq 2 ]
 run "$ENTRY" --bogus
 [ "$status" -eq 2 ]
}

@test "user mode refuses root and otherwise installs through the same flow" {
 printf 'AGENTS_PIPELINE_REPO=example/agents-pipeline\n' > "$TEST_TMP/etc/versions.env"
 export PATH="$TEST_TMP/rootbin:$PATH" AGENT_HOST_ETC="$TEST_TMP/etc" PIPELINE_GETENT_HOME="$HOME"
 PIPELINE_FAKE_UID=0 run "$ENTRY" --user
 [ "$status" -ne 0 ]
 [ "$(call_count bootstrap)" -eq 0 ]
 run "$ENTRY" --user
 [ "$status" -eq 0 ]
 [ "$(call_count bootstrap)" -eq 1 ]
}

@test "user mode forwards a termination signal to the running step and releases the lock" {
 printf 'AGENTS_PIPELINE_REPO=example/agents-pipeline\n' > "$TEST_TMP/etc/versions.env"
 export PATH="$TEST_TMP/rootbin:$PATH" AGENT_HOST_ETC="$TEST_TMP/etc" PIPELINE_GETENT_HOME="$HOME"
 export PIPELINE_BOOTSTRAP_BLOCK=1
 "$ENTRY" --user >"$TEST_TMP/user.log" 2>&1 3>&- &
 entry=$!
 for _ in $(seq 100); do [ -s "$PIPELINE_STATE/bootstrap.pid" ] && break; sleep 0.1; done
 step=$(cat "$PIPELINE_STATE/bootstrap.pid")
 [[ "$step" =~ ^[1-9][0-9]*$ ]]
 HOLDER=$step
 kill -0 "$step"
 kill -TERM "$entry"
 rc=0; wait "$entry" || rc=$?
 [ "$rc" -eq 130 ]
 for _ in $(seq 100); do kill -0 "$step" 2>/dev/null || break; sleep 0.1; done
 run ! kill -0 "$step"
 run python3 -I -c 'import fcntl, sys
f = open(sys.argv[1], "w")
fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)' "$PHOME/.agent-host-refresh.lock"
 [ "$status" -eq 0 ]
}

@test "user mode exits only after the whole refresh group, including a step that ignores TERM" {
 command -v timeout >/dev/null 2>&1 && timeout --version 2>/dev/null | grep -q coreutils || skip 'GNU timeout required'
 printf 'AGENTS_PIPELINE_REPO=example/agents-pipeline\n' > "$TEST_TMP/etc/versions.env"
 mkdir "$TEST_TMP/userbin"
 for tool in id getent; do cp "$FIXTURE/tool" "$TEST_TMP/userbin/$tool"; done
 export PATH="$TEST_TMP/userbin:$PATH" AGENT_HOST_ETC="$TEST_TMP/etc" PIPELINE_GETENT_HOME="$HOME"
 export PIPELINE_BOOTSTRAP_BLOCK=ignore-term
 "$ENTRY" --user >"$TEST_TMP/user.log" 2>&1 3>&- &
 entry=$!
 for _ in $(seq 100); do [ -s "$PIPELINE_STATE/bootstrap.pid" ] && break; sleep 0.1; done
 step=$(cat "$PIPELINE_STATE/bootstrap.pid")
 [[ "$step" =~ ^[1-9][0-9]*$ ]]
 HOLDER=$step
 kill -TERM "$entry"
 rc=0; wait "$entry" || rc=$?
 [ "$rc" -eq 130 ]
 # No polling: when the entry returns, the step and the lock holder are gone.
 run ! kill -0 "$step"
 run python3 -I -c 'import fcntl, sys
f = open(sys.argv[1], "w")
fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)' "$PHOME/.agent-host-refresh.lock"
 [ "$status" -eq 0 ]
}

@test "openspec installer pins the exact version, skips scripts and verifies the result" {
 export PATH="$TEST_TMP/rootbin:$PATH" OPENSPEC_VERSION=1.6.0 AGENT_HOST_ETC="$TEST_TMP/etc"
 run "$INSTALL_OPENSPEC"
 [ "$status" -eq 0 ]
 jq -es '[.[] | select(.tool == "npm" and .args[0] == "install")] | length == 1 and .[0].args == ["install", "-g", "--ignore-scripts", "@fission-ai/openspec@1.6.0"]' "$PIPELINE_CALLS"
 run "$INSTALL_OPENSPEC"
 [ "$status" -eq 0 ]
 [[ "$output" == *'already installed'* ]]
 [ "$(jq -s '[.[] | select(.tool == "npm" and .args[0] == "install")] | length' "$PIPELINE_CALLS")" -eq 1 ]
 printf '1.5.0\n' > "$PIPELINE_STATE/openspec"
 run "$INSTALL_OPENSPEC"
 [ "$status" -eq 0 ]
 [ "$(jq -s '[.[] | select(.tool == "npm" and .args[0] == "install")] | length' "$PIPELINE_CALLS")" -eq 2 ]
 rm "$PIPELINE_STATE/openspec"
 PIPELINE_NPM_INSTALL_AS=1.5.9 run "$INSTALL_OPENSPEC"
 [ "$status" -eq 1 ]
 OPENSPEC_VERSION=latest run "$INSTALL_OPENSPEC"
 [ "$status" -eq 1 ]
 OPENSPEC_VERSION= AGENT_HOST_ETC="$TEST_TMP/missing" run "$INSTALL_OPENSPEC"
 [ "$status" -eq 1 ]
}

@test "setup step asks for GitHub when gh is unauthenticated and installs once it is" {
 export SETUP_USER_SCRIPT="$REPO_ROOT/host/core/bin/agent-host-setup-user"
 run bash -c 'source "$SETUP_USER_SCRIPT"; pipeline_status "$HOME"'
 [ "$output" = pendiente ]
 PIPELINE_GH_AUTH=absent run bash -c 'source "$SETUP_USER_SCRIPT"; setup_pipeline'
 [ "$status" -eq 1 ]
 [[ "$output" == *'Pipeline omitido'* ]]
 [ "$(clone_count)" -eq 0 ]
 run bash -c 'source "$SETUP_USER_SCRIPT"; setup_pipeline'
 [ "$status" -eq 0 ]
 [[ "$output" == *'activo'* ]]
 run bash -c 'source "$SETUP_USER_SCRIPT"; pipeline_status "$HOME"'
 [ "$output" = 1.0.0 ]
 # The bounded Git environment does not leak out of the step's subshell.
 run bash -c 'source "$SETUP_USER_SCRIPT"; setup_pipeline >/dev/null 2>&1; printf "%s" "${GIT_SSH_COMMAND-unset}"'
 [ "$output" = unset ]
 AGENTS_PIPELINE_REPO= run bash -c 'source "$SETUP_USER_SCRIPT"; setup_pipeline; pipeline_status "$HOME"'
 [ "$status" -eq 0 ]
 [[ "$output" == *deshabilitado* ]]
}

write_versions() {
 run bash -c 'set -euo pipefail
  log() { printf "%s %s\n" "$1" "$2" >&2; }
  run() { "$@"; }
  dry_run=0
  eval "$(sed -n "/^write_versions_env() {\$/,/^}\$/p" "$1")"
  write_versions_env "$2"
  source "$AGENT_HOST_ETC/versions.env"
  printf "repo=%s\n" "${AGENTS_PIPELINE_REPO-unset}"' _ "$REPO_ROOT/host/core/provision" "$1"
}

@test "provision appends only a valid SSM pipeline repository to versions.env" {
 mkdir -p "$TEST_TMP/bundle" "$TEST_TMP/pwn"
 printf 'NODE_MAJOR=22\nAGENTS_PIPELINE_REPO=\n' > "$TEST_TMP/bundle/versions.env"
 export AGENT_HOST_RUNTIME_DIR="$TEST_TMP/bundle" AGENT_HOST_ETC="$TEST_TMP/etc2"
 write_versions ''
 [ "$status" -eq 0 ]
 [[ "$output" == *'repo='* && "$output" != *'repo=example'* ]]
 cmp "$TEST_TMP/bundle/versions.env" "$AGENT_HOST_ETC/versions.env"
 write_versions example/agents-pipeline
 [ "$status" -eq 0 ]
 [[ "$output" == *'repo=example/agents-pipeline'* ]]
 [ "$(ls -l "$AGENT_HOST_ETC/versions.env" | cut -c1-10)" = '-rw-r--r--' ]
 [ -z "$(ls -A "$AGENT_HOST_ETC" | grep '^\.versions\.env\.')" ]
 for bad in 'a/b;touch $TEST_TMP/pwn/x' 'a/$(touch $TEST_TMP/pwn/y)' '../x' 'a/..' 'a/b c' 'https://github.com/a/b' 'a/b
AGENTS_PIPELINE_REPO=c/d'; do
  write_versions "$bad"
  [ "$status" -eq 0 ]
  [[ "$output" == *'not OWNER/REPO'* ]]
  run ! grep -q '^AGENTS_PIPELINE_REPO=.' "$AGENT_HOST_ETC/versions.env"
  [ -z "$(ls -A "$TEST_TMP/pwn")" ]
 done
}
