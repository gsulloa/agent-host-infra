#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
setup() {
 REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
 TEST_TMP=$(mktemp -d)
 LIB="$REPO_ROOT/host/core/lib/setup.sh"
 USER_SCRIPT="$REPO_ROOT/host/core/bin/agent-host-setup-user"
 SUPERVISOR="$REPO_ROOT/host/core/bin/agent-host-setup"
 PTY="$REPO_ROOT/tests/fixtures/setup/pty.py"
 export HOME="$TEST_TMP/home" SETUP_AUTH_STATE_DIR="$TEST_TMP/auth" SETUP_TOOL_CALLS="$TEST_TMP/calls" SETUP_NVM_CALLS="$TEST_TMP/nvm-calls"
 export SETUP_REAL_GIT="$(command -v git)"
 mkdir -p "$HOME" "$TEST_TMP/bin" "$TEST_TMP/auth" "$TEST_TMP/logs"
 for tool in gh codex claude git; do cp "$REPO_ROOT/tests/fixtures/setup/tool" "$TEST_TMP/bin/$tool"; done
 export PATH="$TEST_TMP/bin:$PATH"
 export SETUP_USER_SCRIPT="$USER_SCRIPT" SETUP_LIB="$LIB" SETUP_DIAGNOSTICS="$TEST_TMP/logs"
 source "$REPO_ROOT/host/versions.env"
 export GH_VERSION CODEX_VERSION CLAUDE_CODE_VERSION NVM_VERSION NVM_COMMIT PROJECT_NODE_VERSION
 unset SETUP_INPUT SETUP_LOGIN_RC SETUP_CLONE_RC SETUP_NVM_DIRTY SETUP_NVM_COMMIT XDG_CONFIG_HOME GIT_CONFIG_GLOBAL SETUP_FAKE_GH_WRITE_GIT
}
teardown() { rm -rf "$TEST_TMP"; }

@test "remote entrypoints reject non TTY and personal helper rejects wrong identity under PTY" {
 run "$SUPERVISOR" --request 0123456789abcdef0123456789abcdef
 [ "$status" -eq 1 ]
 [[ "$output" == *'TTY'* ]]
 run "$USER_SCRIPT" "$TEST_TMP/logs" 0
 [ "$status" -eq 1 ]
 run python3 "$PTY" "$USER_SCRIPT" "$TEST_TMP/logs" 0
 [ "$status" -eq 1 ]
 [[ "$output" == *'Identidad/HOME/cwd incorrecto'* ]]
 [ ! -e "$SETUP_TOOL_CALLS" ]
}

@test "repository allowlist rejects traversal credentials protocols and shell payloads literally" {
 run bash -c 'source "$SETUP_LIB"; setup_repo https://github.com/owner/repo.git'
 [ "$status" -eq 0 ]
 [ "$output" = owner/repo ]
 for value in '--config=foo' 'a/../b' 'a/re..po' 'a/repo;touch-marker' '$(touch marker)/repo' 'a/`touch marker`' 'https://user:pass@github.com/a/b' 'https://evil.test/a/b' 'https://github.com/a/b?token=fake' 'git@github.com:a/b' 'ext::touch marker' 'file:///tmp/repo' 'a/-repo' $'a/repo\n'; do
  export REPO_INPUT=$value
  run bash -c 'source "$SETUP_LIB"; setup_repo "$REPO_INPUT"'
  [ "$status" -eq 1 ]
 done
 [ ! -e marker ]
}

@test "clone preserves existing destinations blocks symlink escapes and disables rewrites" {
 run bash -c 'source "$SETUP_LIB"; setup_clone "$HOME" org/repo'
 [ "$status" -eq 0 ]
 jq -es '.[0] | .protocol == "https" and .global == "/dev/null" and (.args | index("http.followRedirects=false")) != null' "$SETUP_TOOL_CALLS"
 printf preserved > "$HOME/worktrees/org/repo/marker"
 run bash -c 'source "$SETUP_LIB"; setup_clone "$HOME" org/repo'
 [ "$status" -eq 0 ]
 [ "$(cat "$HOME/worktrees/org/repo/marker")" = preserved ]
 [ "$(wc -l < "$SETUP_TOOL_CALLS" | tr -d ' ')" -eq 1 ]
 mkdir "$TEST_TMP/outside"
 ln -s "$TEST_TMP/outside" "$HOME/worktrees/escape"
 run bash -c 'source "$SETUP_LIB"; setup_clone "$HOME" escape/repo'
 [ "$status" -eq 1 ]
 [ ! -e "$TEST_TMP/outside/repo" ]
 export SETUP_CLONE_RC=1
 run bash -c 'source "$SETUP_LIB"; setup_clone "$HOME" org/partial'
 [ "$status" -eq 1 ]
 [ -d "$HOME/worktrees/org/partial" ]
}

@test "Git identity preserves defaults accepts literal values and requires replacement" {
 export SETUP_INPUT=$'Ada $(touch marker) "Lovelace"\nada@example.invalid\n'
 run python3 "$PTY" bash -c 'source "$SETUP_USER_SCRIPT"; setup_identity'
 [ "$status" -eq 0 ]
 [ "$("$SETUP_REAL_GIT" config --global --get user.name)" = 'Ada $(touch marker) "Lovelace"' ]
 [ ! -e marker ]
 export SETUP_INPUT=$'\n\n'
 run python3 "$PTY" bash -c 'source "$SETUP_USER_SCRIPT"; setup_identity'
 [ "$status" -eq 0 ]
 [ "$("$SETUP_REAL_GIT" config --global --get user.email)" = ada@example.invalid ]
 export SETUP_INPUT=$'r\nNew Name\nr\nnew@example.invalid\n'
 run python3 "$PTY" bash -c 'source "$SETUP_USER_SCRIPT"; setup_identity'
 [ "$status" -eq 0 ]
 [ "$("$SETUP_REAL_GIT" config --global --get user.name)" = 'New Name' ]
}

@test "Git identity rejects control input and home symlinks" {
 run bash -c 'source "$SETUP_LIB"; setup_text $'"'"'bad\tname'"'"''
 [ "$status" -eq 1 ]
 ln -s "$TEST_TMP/outside" "$HOME/.gitconfig"
 run bash -c 'source "$SETUP_USER_SCRIPT"; setup_identity'
 [ "$status" -eq 1 ]
 [ ! -e "$TEST_TMP/outside" ]
}

@test "pinned nvm is idempotent and project Node never replaces system PATH" {
 run bash -c 'source "$SETUP_LIB"; before=$PATH; setup_nvm "$HOME" "$NVM_VERSION" "$NVM_COMMIT" "$PROJECT_NODE_VERSION" && [[ "$PATH" == "$before" ]]'
 [ "$status" -eq 0 ]
 [ -x "$HOME/.nvm/versions/node/v22.16.0/bin/node" ]
 printf '# custom content\n' >> "$HOME/.bashrc"
 run bash -c 'source "$SETUP_LIB"; setup_nvm "$HOME" "$NVM_VERSION" "$NVM_COMMIT" "$PROJECT_NODE_VERSION"'
 [ "$status" -eq 0 ]
 [ "$(grep -c '^# agent-host nvm$' "$HOME/.bashrc")" -eq 1 ]
 grep -q '^# custom content$' "$HOME/.bashrc"
 grep -q -- '--no-use' "$HOME/.profile"
 [ "$(jq -s '[.[] | select(.tool=="git" and (.args | index("clone")) != null)] | length' "$SETUP_TOOL_CALLS")" -eq 1 ]
}

@test "nvm refuses npm prefix mismatched pins dirty trees and external profile symlinks" {
 printf 'prefix=/usr/local\n' > "$HOME/.npmrc"
 run bash -c 'source "$SETUP_LIB"; setup_nvm "$HOME" "$NVM_VERSION" "$NVM_COMMIT" "$PROJECT_NODE_VERSION"'
 [ "$status" -eq 1 ]
 [ ! -d "$HOME/.nvm" ]
 rm "$HOME/.npmrc"
 export SETUP_NVM_COMMIT=0000000000000000000000000000000000000000
 run bash -c 'source "$SETUP_LIB"; setup_nvm "$HOME" "$NVM_VERSION" "$NVM_COMMIT" "$PROJECT_NODE_VERSION"'
 [ "$status" -eq 1 ]
 unset SETUP_NVM_COMMIT
 export SETUP_NVM_DIRTY=M
 run bash -c 'source "$SETUP_LIB"; setup_nvm "$HOME" "$NVM_VERSION" "$NVM_COMMIT" "$PROJECT_NODE_VERSION"'
 [ "$status" -eq 1 ]
 unset SETUP_NVM_DIRTY
 ln -s "$TEST_TMP/external" "$HOME/.profile"
 run bash -c 'source "$SETUP_LIB"; setup_nvm "$HOME" "$NVM_VERSION" "$NVM_COMMIT" "$PROJECT_NODE_VERSION"'
 [ "$status" -eq 1 ]
 [ ! -e "$TEST_TMP/external" ]
}

@test "nvm pin is the peeled commit: an annotated tag SHA is refused and an existing clone is kept" {
 # Real v0.42.0 objects (see tests/fixtures/setup/tool). Regression for #39.
 local tag_object=d849570131111dc1c5bc7aac5f7c1fb4de8fbe86
 [ "$NVM_COMMIT" != "$tag_object" ]
 [ "$(git -C "$HOME" rev-parse 'v0.42.0^{}')" = "$NVM_COMMIT" ]
 run bash -c 'source "$SETUP_LIB"; setup_nvm "$HOME" "$NVM_VERSION" d849570131111dc1c5bc7aac5f7c1fb4de8fbe86 "$PROJECT_NODE_VERSION"'
 [ "$status" -eq 1 ]
 [[ "$output" == *'nvm ajeno o de otro pin; conservado.'* ]]
 [ -f "$HOME/.nvm/nvm.sh" ]
 [ ! -e "$SETUP_NVM_CALLS" ]
 # Same ~/.nvm (as on the deployed host) completes with the pin, without recloning.
 run bash -c 'source "$SETUP_LIB"; setup_nvm "$HOME" "$NVM_VERSION" "$NVM_COMMIT" "$PROJECT_NODE_VERSION"'
 [ "$status" -eq 0 ]
 [ -x "$HOME/.nvm/versions/node/v$PROJECT_NODE_VERSION/bin/node" ]
 [ "$(jq -s '[.[] | select(.tool=="git" and (.args | index("clone")) != null)] | length' "$SETUP_TOOL_CALLS")" -eq 1 ]
 jq -es --arg nvm "$HOME/.nvm" 'map(select(.tool=="git" and .args[0]=="-C" and .args[1]==$nvm and (.args | index("rev-parse")) != null)) | length > 0 and all(.args[-1] == "HEAD^{commit}")' "$SETUP_TOOL_CALLS"
}

@test "official login argv and temporary diagnostics retain only persistent OAuth caches" {
 run python3 "$PTY" bash -c 'source "$SETUP_USER_SCRIPT"; diagnostics=$SETUP_DIAGNOSTICS; source "$(dirname "$SETUP_USER_SCRIPT")/../../versions.env"; for p in gh codex claude; do setup_auth "$p" || exit; done'
 [ "$status" -eq 0 ]
 [[ "$output" == *SETUP_FAKE_CODE_726* ]]
 jq -es 'map(select(.tool=="codex" and (.args | index("--device-auth")) != null)) | length == 1' "$SETUP_TOOL_CALLS"
 jq -es 'map(select(.tool=="claude" and (.args | index("--claudeai")) != null)) | length == 1' "$SETUP_TOOL_CALLS"
 jq -es 'map(select(.tool=="gh" and (.args | index("--web")) != null)) | .[0].args == ["auth","login","--hostname","github.com","--git-protocol","https","--web"]' "$SETUP_TOOL_CALLS"
 ! rg 'logout|setup-token|with-api-key|SETUP_FAKE_CODE_726' "$SETUP_TOOL_CALLS"
 rm -rf "$TEST_TMP/logs"
 ! rg -l 'SETUP_FAKE_CODE_726' "$HOME" "$TEST_TMP/auth"
 [ "$(stat -c %a "$HOME/.codex/mock-cache" 2>/dev/null || stat -f %Lp "$HOME/.codex/mock-cache")" = 600 ]
}

@test "existing sessions resume without login and API methods are preserved as pending" {
 for provider in gh codex claude; do printf subscription > "$TEST_TMP/auth/$provider"; done
 run bash -c 'source "$SETUP_USER_SCRIPT"; diagnostics=$SETUP_DIAGNOSTICS; for p in gh codex claude; do setup_auth "$p" || exit; done'
 [ "$status" -eq 0 ]
 ! rg '"login".*--device-auth|"auth", "login"' "$SETUP_TOOL_CALLS"
 printf api > "$TEST_TMP/auth/codex"
 run bash -c 'source "$SETUP_USER_SCRIPT"; diagnostics=$SETUP_DIAGNOSTICS; setup_auth codex'
 [ "$status" -eq 1 ]
 [ "$(cat "$TEST_TMP/auth/codex")" = api ]
 [[ "$output" == *'otro método existente conservado'* ]]
}

@test "failed device login does not manufacture authenticated status and skip/quit are bounded" {
 export SETUP_LOGIN_RC=1
 run python3 "$PTY" bash -c 'source "$SETUP_USER_SCRIPT"; diagnostics=$SETUP_DIAGNOSTICS; source "$(dirname "$SETUP_USER_SCRIPT")/../../versions.env"; setup_auth codex'
 [ "$status" -eq 1 ]
 [ ! -e "$TEST_TMP/auth/codex" ]
 export SETUP_INPUT=$'s\n'
 run python3 "$PTY" bash -c 'source "$SETUP_LIB"; setup_step example false'
 [ "$status" -eq 2 ]
 export SETUP_INPUT=$'e\ns\n'
 run python3 "$PTY" bash -c 'source "$SETUP_LIB"; setup_step example false'
 [ "$status" -eq 2 ]
 export SETUP_INPUT=$'q\n'
 run python3 "$PTY" bash -c 'source "$SETUP_LIB"; setup_step example false'
 [ "$status" -eq 130 ]
}

@test "agent logging default is understood but disk malformed unknown and shell overrides fail" {
 printf '{"Ssm":{"SessionLogsDestination":"none"},"S3":{"LogBucket":"","LogKey":""}}' > "$TEST_TMP/template"
 export SETUP_CONFIG="$TEST_TMP/config" SETUP_TEMPLATE="$TEST_TMP/template"
 run bash -c 'source "$SETUP_LIB"; setup_agent_config_safe "$SETUP_CONFIG" "$SETUP_TEMPLATE"'
 [ "$status" -eq 0 ]
 for document in '{"Ssm":{"SessionLogsDestination":"disk"}}' '{"Ssm":{"SessionLogsDestination":null}}' '{"unknown":{}}' '{"S3":{"LogBucket":"fake"}}' 'invalid'; do
  printf '%s' "$document" > "$TEST_TMP/config"
  run bash -c 'source "$SETUP_LIB"; setup_agent_config_safe "$SETUP_CONFIG" "$SETUP_TEMPLATE"'
  [ "$status" -eq 1 ]
 done
 printf '{"Ssm":{"SessionLogsDestination":"none"}}' > "$TEST_TMP/config"
 run bash -c 'source "$SETUP_LIB"; setup_agent_config_safe "$SETUP_CONFIG" "$SETUP_TEMPLATE"'
 [ "$status" -eq 0 ]
}

@test "lease cleanup is exact preserves operator hold and siblings and deadline cannot extend" {
 export SETUP_LEASE_ROOT="$TEST_TMP/leases"
 printf 1700009999 > "$TEST_TMP/operator-hold"
 run bash -c 'source "$SETUP_LIB"; a=$(setup_lease_create "$SETUP_LEASE_ROOT" 1700000000); b=$(setup_lease_create "$SETUP_LEASE_ROOT" 1700000000); setup_lease_active "$a" 1700000100 || exit 1; setup_lease_remove "$a"; [[ -d "$b" ]] && ! setup_lease_active "$b" 1700003600'
 [ "$status" -eq 0 ]
 [ "$(cat "$TEST_TMP/operator-hold")" = 1700009999 ]
 lease=$(find "$TEST_TMP/leases" -name until)
 printf 1700003601 > "$lease"
 export SETUP_LEASE_DIR="$(dirname "$lease")"
 run bash -c 'source "$SETUP_LIB"; setup_lease_active "$SETUP_LEASE_DIR" 1700000100'
 [ "$status" -eq 1 ]
 printf 'BASH_VERSINFO[$(touch marker)]' > "$lease"
 run bash -c 'source "$SETUP_LIB"; setup_lease_active "$SETUP_LEASE_DIR" 1700000100'
 [ "$status" -eq 1 ]
 [ ! -e marker ]
}

@test "personal launch clears secrets and home overrides while preserving three terminal descriptors" {
 cat > "$TEST_TMP/bin/timeout" <<'FAKE'
#!/usr/bin/env bash
shift 3
exec "$@"
FAKE
 cat > "$TEST_TMP/bin/runuser" <<'FAKE'
#!/usr/bin/env bash
[[ "$1 $2 $3" == '-u agent --' ]] || exit 1
shift 3
exec "$@"
FAKE
 cat > "$TEST_TMP/personal" <<'FAKE'
[[ -t 0 && -t 1 && -t 2 ]] || exit 1
[[ "$HOME:$USER:$LOGNAME:$PATH" == '/home/agent:agent:agent:/usr/local/bin:/usr/bin:/bin' ]] || exit 1
[[ -z "${OPENAI_API_KEY+x}${GH_TOKEN+x}${AWS_PROFILE+x}${CODEX_HOME+x}${CLAUDE_CONFIG_DIR+x}${BASH_ENV+x}${ENV+x}" ]] || exit 1
printf 'clean environment and TTY\n'
FAKE
 chmod +x "$TEST_TMP/bin/timeout" "$TEST_TMP/bin/runuser"
 export SETUP_ENTRY="$TEST_TMP/personal"
 run python3 "$PTY" bash -c 'source "$SETUP_LIB"; export OPENAI_API_KEY=FAKE GH_TOKEN=FAKE AWS_PROFILE=FAKE CODEX_HOME=/wrong CLAUDE_CONFIG_DIR=/wrong BASH_ENV=/dev/null ENV=/wrong; setup_personal_session 300 "$SETUP_ENTRY" "$SETUP_DIAGNOSTICS" 0'
 [ "$status" -eq 0 ]
 [[ "$output" == *'clean environment and TTY'* ]]
}

@test "signal cleanup removes only the owned lease and abrupt exit still expires" {
 export SETUP_LEASE_ROOT="$TEST_TMP/leases"
 for sig in HUP INT TERM; do
  export SETUP_SIGNAL=$sig
  run bash -c 'source "$SETUP_LIB"; lease=$(setup_lease_create "$SETUP_LEASE_ROOT" 1700000000); trap '\''setup_lease_remove "$lease"'\'' EXIT; trap '\''exit 130'\'' HUP INT TERM; kill -"$SETUP_SIGNAL" $$'
  [ "$status" -eq 130 ]
  [ "$(find "$TEST_TMP/leases" -name until | wc -l | tr -d ' ')" -eq 0 ]
 done
 run bash -c 'source "$SETUP_LIB"; lease=$(setup_lease_create "$SETUP_LEASE_ROOT" 1700000000); ! setup_lease_active "$lease" 1700003601'
 [ "$status" -eq 0 ]
}

@test "assistant summary supports skip and cancellation without leaking captured login status" {
 export SETUP_INPUT=$'s\ns\ns\ns\ns\ns\ns\n'
 run python3 "$PTY" bash -c 'source "$SETUP_USER_SCRIPT"; diagnostics=$SETUP_DIAGNOSTICS; source "$(dirname "$SETUP_USER_SCRIPT")/../../versions.env"; AGENTS_PIPELINE_REPO=; setup_user_flow'
 [ "$status" -eq 2 ]
 [[ "$output" == *'Completado con pendientes'* ]]
 [[ "$output" != *SETUP_FAKE_CODE_726* ]]
 export SETUP_INPUT=$'q\n'
 run python3 "$PTY" bash -c 'source "$SETUP_USER_SCRIPT"; diagnostics=$SETUP_DIAGNOSTICS; source "$(dirname "$SETUP_USER_SCRIPT")/../../versions.env"; AGENTS_PIPELINE_REPO=; setup_user_flow'
 [ "$status" -eq 130 ]
 [[ "$output" == *'Interrumpido'* ]]
}

@test "foreground process group keeps controlling TTY and timeout bounds CLI grandchildren" {
 # This exercises the same launch primitive as the privileged supervisor,
 # without root, AWS, runuser or real CLI authentication.
 export SETUP_INPUT=''
 run python3 "$PTY" bash -c 'source "$SETUP_LIB"; setup_foreground timeout -k 1s 1 bash -c '\''[[ -t 0 && -t 1 && -t 2 ]] || exit 17; bash -c "sleep 3; touch \\"\$HOME/escaped-child\\"" & wait'\'''
 [ "$status" -eq 124 ]
 [[ "$output" != *'0<&0'* ]]
 sleep 3
 [ ! -e "$HOME/escaped-child" ]
}

@test "full personal flow completes and second execution preserves config repos and sessions" {
 export SETUP_INPUT=$'e\nFirst Person\nfirst@example.invalid\ne\ne\ne\ne\ne\ne\norg/repo\n\n'
 run python3 "$PTY" bash -c 'source "$SETUP_USER_SCRIPT"; diagnostics=$SETUP_DIAGNOSTICS; source "$(dirname "$SETUP_USER_SCRIPT")/../../versions.env"; AGENTS_PIPELINE_REPO=; setup_user_flow'
 [ "$status" -eq 0 ]
 [[ "$output" == *'Completo.'* ]]
 [[ "$output" == *'openspec: '* && "$output" == *'agents-pipeline: deshabilitado'* ]]
 printf kept > "$HOME/worktrees/org/repo/marker"
 before=$(jq -s '[.[] | select((.args | index("--device-auth")) != null or (.args | index("--web")) != null or (.args | index("--claudeai")) != null)] | length' "$SETUP_TOOL_CALLS")
 export SETUP_INPUT=$'e\n\n\ne\ne\ne\ne\ne\ne\norg/repo\n\n'
 run python3 "$PTY" bash -c 'source "$SETUP_USER_SCRIPT"; diagnostics=$SETUP_DIAGNOSTICS; source "$(dirname "$SETUP_USER_SCRIPT")/../../versions.env"; AGENTS_PIPELINE_REPO=; setup_user_flow'
 [ "$status" -eq 0 ]
 [[ "$output" != *SETUP_FAKE_CODE_726* ]]
 [ "$(cat "$HOME/worktrees/org/repo/marker")" = kept ]
 after=$(jq -s '[.[] | select((.args | index("--device-auth")) != null or (.args | index("--web")) != null or (.args | index("--claudeai")) != null)] | length' "$SETUP_TOOL_CALLS")
 [ "$before" = "$after" ]
}

git_installer_fakes() {
 export GIT_PACKAGE_VERSION=1:2.43.0-1ubuntu7.4 SETUP_GIT_INSTALLER="$REPO_ROOT/host/agents/git/install.sh"
 export SETUP_APT_CALLS="$TEST_TMP/apt-calls"
 : > "$SETUP_APT_CALLS"
 cat > "$TEST_TMP/bin/dpkg-query" <<'FAKE'
#!/usr/bin/env bash
printf '%s' "${SETUP_GIT_INSTALLED:-}"
FAKE
 cat > "$TEST_TMP/bin/dpkg" <<'FAKE'
#!/usr/bin/env bash
if [[ "$1" == --print-architecture ]]; then printf '%s' "${SETUP_GIT_ARCH:-arm64}"; exit 0; fi
[[ "$1" == --compare-versions ]] || exit 2
a=$2 op=$3 b=$4
[[ "$a" != "$b" ]] || { [[ "$op" == ge ]]; exit; }
top=$(printf '%s\n%s\n' "$a" "$b" | sort -V | tail -1)
if [[ "$op" == gt || "$op" == ge ]]; then [[ "$top" == "$a" ]]; else exit 2; fi
FAKE
 cat > "$TEST_TMP/bin/apt-get" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SETUP_APT_CALLS"
FAKE
 cat > "$TEST_TMP/bin/apt-cache" <<'FAKE'
#!/usr/bin/env bash
[[ "${SETUP_GITMAN_MISSING:-0}" == 1 && "$2" == git-man ]] && exit 0
for v in ${SETUP_GIT_OFFERED:-$GIT_PACKAGE_VERSION}; do
 printf '%s | %s | https://%s/ubuntu-ports noble-updates/main arm64 Packages\n' "$2" "$v" "${SETUP_GIT_ORIGIN:-ports.ubuntu.com}"
done
if [[ -n "${SETUP_GIT_FOREIGN_VERSION:-}" ]]; then
 printf '%s | %s | https://evil.test/ubuntu noble/main arm64 Packages\n' "$2" "$SETUP_GIT_FOREIGN_VERSION"
fi
FAKE
 chmod +x "$TEST_TMP/bin/dpkg" "$TEST_TMP/bin/dpkg-query" "$TEST_TMP/bin/apt-get" "$TEST_TMP/bin/apt-cache"
}

git_install_run() { run bash -c 'source "$SETUP_GIT_INSTALLER"; git_install_package'; }

@test "Git installer installs the exact pin when absent and is idempotent" {
 git_installer_fakes
 git_install_run
 [ "$status" -eq 0 ]
 grep -Fxq 'install -y --no-install-recommends git=1:2.43.0-1ubuntu7.4 git-man=1:2.43.0-1ubuntu7.4' "$SETUP_APT_CALLS"
 export SETUP_GIT_INSTALLED=$GIT_PACKAGE_VERSION
 count=$(wc -l < "$SETUP_APT_CALLS")
 git_install_run
 [ "$status" -eq 0 ]
 [ "$(wc -l < "$SETUP_APT_CALLS")" = "$count" ]
}

@test "Git installer accepts a newer Ubuntu revision of the same upstream without apt" {
 git_installer_fakes
 export SETUP_GIT_INSTALLED=1:2.43.0-1ubuntu7.5
 git_install_run
 [ "$status" -eq 0 ]
 [[ "$output" == *'satisfies pin'* ]]
 [ ! -s "$SETUP_APT_CALLS" ]
}

@test "Git installer refuses another upstream without downgrading" {
 git_installer_fakes
 export SETUP_GIT_INSTALLED=1:2.45.0-1
 git_install_run
 [ "$status" -eq 1 ]
 [[ "$output" == *'different upstream'* ]]
 [ ! -s "$SETUP_APT_CALLS" ]
}

@test "Git installer upgrades an old revision to the highest Ubuntu revision of the same upstream" {
 git_installer_fakes
 export SETUP_GIT_INSTALLED=1:2.43.0-1ubuntu7.3 SETUP_GIT_OFFERED='1:2.43.0-1ubuntu7 1:2.43.0-1ubuntu7.5'
 git_install_run
 [ "$status" -eq 0 ]
 grep -Fxq 'install -y --no-install-recommends git=1:2.43.0-1ubuntu7.5 git-man=1:2.43.0-1ubuntu7.5' "$SETUP_APT_CALLS"
 run ! grep -q 'git=1:2.43.0-1ubuntu7 ' "$SETUP_APT_CALLS"
}

@test "Git installer refuses offers from another upstream, foreign origin, missing git-man or architecture" {
 git_installer_fakes
 SETUP_GIT_OFFERED='1:2.43.0-1ubuntu7 1:2.45.0-1' git_install_run
 [ "$status" -eq 1 ]
 run ! grep -q '^install ' "$SETUP_APT_CALLS"
 SETUP_GIT_ORIGIN=evil.test git_install_run
 [ "$status" -eq 1 ]
 run ! grep -q '^install ' "$SETUP_APT_CALLS"
 SETUP_GIT_OFFERED=1:2.43.0-1ubuntu7.5 SETUP_GIT_FOREIGN_VERSION=1:2.43.0-1ubuntu7.5 git_install_run
 [ "$status" -eq 1 ]
 run ! grep -q '^install ' "$SETUP_APT_CALLS"
 SETUP_GITMAN_MISSING=1 git_install_run
 [ "$status" -eq 1 ]
 run ! grep -q '^install ' "$SETUP_APT_CALLS"
 SETUP_GIT_ARCH=riscv64 git_install_run
 [ "$status" -eq 1 ]
}

@test "Git installer requires the Ubuntu archive at the start of the origin URL" {
 git_installer_fakes
 SETUP_GIT_ORIGIN='evil.test/https://ports.ubuntu.com' git_install_run
 [ "$status" -eq 1 ]
 run ! grep -q '^install ' "$SETUP_APT_CALLS"
 SETUP_GIT_ORIGIN='evil.test/?x=https://archive.ubuntu.com' git_install_run
 [ "$status" -eq 1 ]
 run ! grep -q '^install ' "$SETUP_APT_CALLS"
 SETUP_GIT_ORIGIN=us.archive.ubuntu.com git_install_run
 [ "$status" -eq 0 ]
 grep -Fxq 'install -y --no-install-recommends git=1:2.43.0-1ubuntu7.4 git-man=1:2.43.0-1ubuntu7.4' "$SETUP_APT_CALLS"
}

@test "setup_tool_pinned accepts a newer Ubuntu revision only for git" {
 git_installer_fakes
 pinned() { bash -c 'source "$SETUP_LIB"; setup_tool_pinned "$@"' _ "$@"; }
 pinned git 1:2.43.0-1ubuntu7.5 1:2.43.0-1ubuntu7.4
 pinned git 1:2.43.0-1ubuntu7.4 1:2.43.0-1ubuntu7.4
 run ! pinned git 1:2.43.0-1ubuntu7.3 1:2.43.0-1ubuntu7.4
 run ! pinned git 1:2.45.0-1 1:2.43.0-1ubuntu7.4
 run ! pinned git '' 1:2.43.0-1ubuntu7.4
 run ! pinned gh 2.106.0 2.105.0
 pinned gh 2.105.0 2.105.0
}

@test "setup_foreground prints no job text or notifications and keeps output and exit code" {
 export SETUP_INPUT=''
 run python3 "$PTY" bash -c 'source "$SETUP_LIB"; setup_foreground bash -c "[[ -t 0 && -t 1 ]] && echo child-tty; exit 7"; rc=$?; echo "rc=$rc flags=$-"; sleep 0.1 & wait; echo end'
 [ "$status" -eq 0 ]
 [[ "$output" == *child-tty* && "$output" == *rc=7* && "$output" == *end* ]]
 [[ "$output" != *'0<&0'* && "$output" != *'"$@"'* && "$output" != *Done* && "$output" != *'[1]'* ]]
 flags=${output#*flags=}
 flags=${flags%%$'\n'*}
 [[ "$flags" != *m* ]]
}

@test "real Git identity and helper refuse XDG file and ancestor symlinks before mutation" {
 ln -sf "$SETUP_REAL_GIT" "$TEST_TMP/bin/git"
 export SETUP_FAKE_GH_WRITE_GIT=1
 printf subscription > "$TEST_TMP/auth/gh"
 for kind in file git-directory xdg-directory; do
  case "$kind" in
   file)
    mkdir -p "$HOME/.config/git" "$TEST_TMP/outside"
    printf '[user]\n name = Original\n email = original@example.invalid\n' > "$TEST_TMP/outside/config"
    ln -s "$TEST_TMP/outside/config" "$HOME/.config/git/config" ;;
   git-directory)
    rm "$HOME/.config/git/config"
    rmdir "$HOME/.config/git"
    ln -s "$TEST_TMP/outside" "$HOME/.config/git" ;;
   xdg-directory)
    rm "$HOME/.config/git"
    rmdir "$HOME/.config"
    mkdir "$TEST_TMP/outside/git"
    cp "$TEST_TMP/outside/config" "$TEST_TMP/outside/git/config"
    ln -s "$TEST_TMP/outside" "$HOME/.config" ;;
  esac
  cp "$TEST_TMP/outside/config" "$TEST_TMP/before"
  export SETUP_INPUT=$'r\nNew identity\nr\nnew@example.invalid\n'
  run python3 "$PTY" bash -c 'source "$SETUP_USER_SCRIPT"; setup_identity'
  [ "$status" -eq 1 ]
  [ ! -e "$HOME/.gitconfig" ]
  cmp "$TEST_TMP/outside/config" "$TEST_TMP/before"
  run python3 "$PTY" bash -c 'source "$SETUP_USER_SCRIPT"; diagnostics=$SETUP_DIAGNOSTICS; setup_github'
  [ "$status" -eq 1 ]
  cmp "$TEST_TMP/outside/config" "$TEST_TMP/before"
  if [[ "$kind" == xdg-directory ]]; then cmp "$TEST_TMP/outside/git/config" "$TEST_TMP/before"; fi
 done
 [ ! -e "$SETUP_TOOL_CALLS" ]
}

@test "real Git preserves valid XDG identity storage and helper without creating gitconfig" {
 ln -sf "$SETUP_REAL_GIT" "$TEST_TMP/bin/git"
 mkdir -p "$HOME/.config/git"
 printf '[user]\n name = Original\n email = original@example.invalid\n[unrelated]\n keep = yes\n' > "$HOME/.config/git/config"
 export SETUP_INPUT=$'r\nUpdated Person\nr\nupdated@example.invalid\n'
 run python3 "$PTY" bash -c 'source "$SETUP_USER_SCRIPT"; setup_identity'
 [ "$status" -eq 0 ]
 [ ! -e "$HOME/.gitconfig" ]
 [ "$("$SETUP_REAL_GIT" config --file "$HOME/.config/git/config" --get user.name)" = 'Updated Person' ]
 [ "$("$SETUP_REAL_GIT" config --file "$HOME/.config/git/config" --get unrelated.keep)" = yes ]
 printf subscription > "$TEST_TMP/auth/gh"
 export SETUP_FAKE_GH_WRITE_GIT=1
 run python3 "$PTY" bash -c 'source "$SETUP_USER_SCRIPT"; diagnostics=$SETUP_DIAGNOSTICS; setup_github'
 [ "$status" -eq 0 ]
 [ ! -e "$HOME/.gitconfig" ]
 [ "$("$SETUP_REAL_GIT" config --file "$HOME/.config/git/config" --get credential.https://github.com.helper)" = '!gh auth git-credential' ]
 [ "$("$SETUP_REAL_GIT" config --file "$HOME/.config/git/config" --get unrelated.keep)" = yes ]
}

@test "Git global guard preserves contained XDG override and rejects external config overrides" {
 export XDG_CONFIG_HOME="$HOME/personal-config"
 run bash -c 'source "$SETUP_LIB"; setup_git_global_safe "$HOME"'
 [ "$status" -eq 0 ]
 export XDG_CONFIG_HOME="$TEST_TMP/external-config"
 run bash -c 'source "$SETUP_LIB"; setup_git_global_safe "$HOME"'
 [ "$status" -eq 1 ]
 unset XDG_CONFIG_HOME
 export GIT_CONFIG_GLOBAL="$TEST_TMP/external-git"
 run bash -c 'source "$SETUP_LIB"; setup_git_global_safe "$HOME"'
 [ "$status" -eq 1 ]
 [ ! -e "$GIT_CONFIG_GLOBAL" ]
}

@test "result channel is private correlated one shot and contains only enum metadata" {
 export SETUP_RESULTS="$TEST_TMP/results" SETUP_REQUEST=0123456789abcdef0123456789abcdef
 run bash -c 'source "$SETUP_LIB"; dir=$(setup_result_begin "$SETUP_RESULTS" "$SETUP_REQUEST" 1700000000); setup_result_publish "$dir" "$SETUP_REQUEST" 2; setup_result_take "$SETUP_RESULTS" "$SETUP_REQUEST" 1700000100'
 [ "$status" -eq 0 ]
 [ "$output" = "setup-result-v2:$SETUP_REQUEST:2" ]
 [ ! -e "$SETUP_RESULTS/$SETUP_REQUEST" ]
 run bash -c 'source "$SETUP_LIB"; setup_result_take "$SETUP_RESULTS" "$SETUP_REQUEST" 1700000100'
 [ "$status" -eq 1 ]
 export SETUP_REQUEST=abcdef0123456789abcdef0123456789
 run bash -c 'source "$SETUP_LIB"; dir=$(setup_result_begin "$SETUP_RESULTS" "$SETUP_REQUEST" 1700000000); setup_result_publish "$dir" "$SETUP_REQUEST" 255; setup_result_take "$SETUP_RESULTS" "$SETUP_REQUEST" 1700000100'
 [ "$status" -eq 0 ]
 [ "$output" = "setup-result-v2:$SETUP_REQUEST:1" ]
}

@test "result channel rejects untrusted modes corrupt state replay and expiry and reaps only stale metadata" {
 export SETUP_RESULTS="$TEST_TMP/results" SETUP_REQUEST=0123456789abcdef0123456789abcdef
 run bash -c 'source "$SETUP_LIB"; dir=$(setup_result_begin "$SETUP_RESULTS" "$SETUP_REQUEST" 1700000000); setup_result_publish "$dir" "$SETUP_REQUEST" 0'
 [ "$status" -eq 0 ]
 for value in "setup-result-v2:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa:0" "setup-result-v2:$SETUP_REQUEST:3" invalid; do
  printf '%s\n' "$value" > "$SETUP_RESULTS/$SETUP_REQUEST/result"
  run bash -c 'source "$SETUP_LIB"; setup_result_take "$SETUP_RESULTS" "$SETUP_REQUEST" 1700000100'
  [ "$status" -eq 1 ]
  [ -z "$output" ]
 done
 printf 'setup-result-v2:%s:0\n' "$SETUP_REQUEST" > "$SETUP_RESULTS/$SETUP_REQUEST/result"
 chmod 644 "$SETUP_RESULTS/$SETUP_REQUEST/result"
 run bash -c 'source "$SETUP_LIB"; setup_result_take "$SETUP_RESULTS" "$SETUP_REQUEST" 1700000100'
 [ "$status" -eq 1 ]
 chmod 600 "$SETUP_RESULTS/$SETUP_REQUEST/result"
 run bash -c 'source "$SETUP_LIB"; setup_result_take "$SETUP_RESULTS" "$SETUP_REQUEST" 1700004201'
 [ "$status" -eq 1 ]
 mkdir "$SETUP_RESULTS/unrelated"
 printf preserved > "$SETUP_RESULTS/unrelated/marker"
 run bash -c 'source "$SETUP_LIB"; setup_result_begin "$SETUP_RESULTS" aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa 1700004201'
 [ "$status" -eq 0 ]
 [ ! -e "$SETUP_RESULTS/$SETUP_REQUEST" ]
 [ "$(cat "$SETUP_RESULTS/unrelated/marker")" = preserved ]
}

@test "failed publication and missing result fail closed without modifying other results" {
 export SETUP_RESULTS="$TEST_TMP/results" SETUP_REQUEST=0123456789abcdef0123456789abcdef
 run bash -c 'source "$SETUP_LIB"; setup_result_begin "$SETUP_RESULTS" "$SETUP_REQUEST" 1700000000'
 [ "$status" -eq 0 ]
 run bash -c 'source "$SETUP_LIB"; setup_result_take "$SETUP_RESULTS" "$SETUP_REQUEST" 1700000100'
 [ "$status" -eq 1 ]
 chmod 500 "$SETUP_RESULTS/$SETUP_REQUEST"
 run bash -c 'source "$SETUP_LIB"; setup_result_publish "$SETUP_RESULTS/$SETUP_REQUEST" "$SETUP_REQUEST" 0'
 [ "$status" -eq 1 ]
 [ ! -e "$SETUP_RESULTS/$SETUP_REQUEST/result" ]
 chmod 700 "$SETUP_RESULTS/$SETUP_REQUEST"
 run bash -c 'source "$SETUP_LIB"; setup_result_begin "$SETUP_RESULTS" "$SETUP_REQUEST" 1700000010'
 [ "$status" -eq 1 ]
 export SETUP_REQUEST='../../outside;touch marker'
 run bash -c 'source "$SETUP_LIB"; setup_result_begin "$SETUP_RESULTS" "$SETUP_REQUEST" 1700000000'
 [ "$status" -eq 1 ]
 [ ! -e marker ]
}

@test "root tool choice distinguishes deadline from quit EOF and skip" {
 export SETUP_INPUT=$'q\n'
 run python3 "$PTY" bash -c 'source "$SETUP_LIB"; setup_timed_choice 2'
 [ "$status" -eq 130 ]
 export SETUP_INPUT=$'\004'
 run python3 "$PTY" bash -c 'source "$SETUP_LIB"; setup_timed_choice 2'
 [ "$status" -eq 130 ]
 export SETUP_INPUT=$'s\n'
 run python3 "$PTY" bash -c 'source "$SETUP_LIB"; setup_timed_choice 2'
 [ "$status" -eq 2 ]
 export SETUP_INPUT=''
 run python3 "$PTY" bash -c 'source "$SETUP_LIB"; setup_timed_choice 1'
 [ "$status" -eq 3 ]
}

@test "completion publication follows owned lease cleanup on failure cancellation and deadline" {
 export SETUP_RESULTS="$TEST_TMP/results" SETUP_REQUEST=0123456789abcdef0123456789abcdef SETUP_LEASE_ROOT="$TEST_TMP/leases"
 printf preserved > "$TEST_TMP/operator-hold"
 for code in 0 1 2 130; do
  export SETUP_FINAL_CODE=$code
  run bash -c '
   source "$SETUP_LIB"
   record=$(setup_result_begin "$SETUP_RESULTS" "$SETUP_REQUEST" 1700000000)
   lease=$(setup_lease_create "$SETUP_LEASE_ROOT" 1700000000)
   finish() {
    local code=$?
    trap - EXIT
    setup_lease_remove "$lease" || code=1
    [[ ! -e "$lease" ]] || code=1
    setup_result_publish "$record" "$SETUP_REQUEST" "$code"
   }
   trap finish EXIT
   exit "$SETUP_FINAL_CODE"'
  [ "$status" -eq "$code" ]
  [ "$(find "$TEST_TMP/leases" -name until | wc -l | tr -d ' ')" -eq 0 ]
  run bash -c 'source "$SETUP_LIB"; setup_result_take "$SETUP_RESULTS" "$SETUP_REQUEST" 1700000100'
  [ "$status" -eq 0 ]
  [ "$output" = "setup-result-v2:$SETUP_REQUEST:$code" ]
 done
 [ "$(cat "$TEST_TMP/operator-hold")" = preserved ]
}

@test "login capability checks read the whole help output and preserve failure semantics" {
 export SETUP_FAKE_HELP=large
 for p in codex claude; do
  run bash -c 'source "$SETUP_USER_SCRIPT"; diagnostics=$SETUP_DIAGNOSTICS; setup_auth "$1"' _ "$p"
  [ "$status" -eq 0 ]
 done
 rg -q '"login", "--device-auth"' "$SETUP_TOOL_CALLS"
 rg -q '"login", "--claudeai"' "$SETUP_TOOL_CALLS"
 rm -f "$SETUP_TOOL_CALLS" "$TEST_TMP/auth/codex" "$TEST_TMP/auth/claude"
 export SETUP_FAKE_HELP=missing
 for p in codex claude; do
  run bash -c 'source "$SETUP_USER_SCRIPT"; diagnostics=$SETUP_DIAGNOSTICS; setup_auth "$1"' _ "$p"
  [ "$status" -eq 1 ]
 done
 run ! rg '"login", "--device-auth"|"login", "--claudeai"' "$SETUP_TOOL_CALLS"
 export SETUP_FAKE_HELP=fail
 for p in codex claude; do
  run bash -c 'source "$SETUP_USER_SCRIPT"; diagnostics=$SETUP_DIAGNOSTICS; setup_auth "$1"' _ "$p"
  [ "$status" -eq 1 ]
 done
 run ! rg '"login", "--device-auth"|"login", "--claudeai"' "$SETUP_TOOL_CALLS"
}
