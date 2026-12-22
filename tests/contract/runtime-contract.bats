#!/usr/bin/env bats
# Validate every runtime adapter against the contract in docs/runtimes.md.

bats_require_minimum_version 1.5.0

load helpers

setup() {
	REPO_ROOT=$(repo_root)
	RUNTIMES="$REPO_ROOT/host/runtimes"
	TMPDIR_TEST=$(make_tmpdir)
	export PASEO_HOME="$TMPDIR_TEST/home"
	mkdir -p "$PASEO_HOME"
}

teardown() {
	rm -rf "$TMPDIR_TEST"
}

@test "manifests declare every contract key" {
	for dir in "$RUNTIMES"/*; do
		[[ -d "$dir" ]] || continue
		name=$(basename "$dir")
		manifest="$dir/manifest.env"
		[ -f "$manifest" ]
		for key in RUNTIME_NAME RUNTIME_DEFAULT_VERSION RUNTIME_ARCHS \
			RUNTIME_NODE_MIN RUNTIME_REQUIRED_SECRETS RUNTIME_LOCAL_PORTS \
			RUNTIME_EXTRA_EGRESS RUNTIME_STATE_DIRS RUNTIME_SUPPORTS_RELAY; do
			grep -q "^${key}=" "$manifest"
		done
		declared=$(grep '^RUNTIME_NAME=' "$manifest" | cut -d= -f2-)
		if [[ "$name" == "_template" ]]; then
			[ "$declared" = "template" ]
		else
			[ "$declared" = "$name" ]
		fi
		grep '^RUNTIME_ARCHS=' "$manifest" | grep -q 'arm64'
	done
}

@test "required scripts exist, are executable and have a shebang" {
	for dir in "$RUNTIMES"/*; do
		[[ -d "$dir" ]] || continue
		for script in install.sh uninstall.sh upgrade.sh health.sh activity.sh \
			pre-stop.sh connect.sh; do
			[ -x "$dir/$script" ]
			head -n1 "$dir/$script" | grep -q '^#!'
		done
		[ -f "$dir/runtime.service" ]
	done
}

@test "uninstall preserves persistent runtime state" {
	for dir in "$RUNTIMES"/*; do
		[[ -d "$dir" ]] || continue
		! grep -qE 'rm +([^ ]+ +)*-[A-Za-z]*[rR]' "$dir/uninstall.sh"
	done
}

@test "activity returns valid contract JSON in under 10 seconds" {
	fake_bin "$TMPDIR_TEST/bin" "$REPO_ROOT/host/runtimes/paseo/fixtures/paseo-ls-running.json" reachable 0 0
	export PATH="$TMPDIR_TEST/bin:$PATH"
	for dir in "$RUNTIMES"/*; do
		[[ -d "$dir" ]] || continue
		SECONDS=0
		run "$dir/activity.sh"
		[ "$status" -eq 0 ]
		[ "$SECONDS" -lt 10 ]
		echo "$output" | jq -e 'has("runtime") and has("status") and has("active") and has("signals") and has("reasons")'
		echo "$output" | jq -e '.status == "ok" or .status == "unknown"'
		echo "$output" | jq -e '.active | type == "boolean"'
		echo "$output" | jq -e '.signals | type == "object"'
		echo "$output" | jq -e '.reasons | type == "array"'
	done
}

@test "activity degrades to unknown/inactive when the CLI fails" {
	fake_bin "$TMPDIR_TEST/bin-fail" "" unreachable 0 1
	export PATH="$TMPDIR_TEST/bin-fail:$PATH"
	for dir in "$RUNTIMES"/*; do
		[[ -d "$dir" ]] || continue
		run "$dir/activity.sh"
		[ "$status" -eq 0 ]
		echo "$output" | jq -e '.active == false'
		echo "$output" | jq -e '.status == "unknown"'
	done
}

@test "connect --info never prints credentials" {
	for dir in "$RUNTIMES"/*; do
		[[ -d "$dir" ]] || continue
		run "$dir/connect.sh" --info
		[ "$status" -eq 0 ]
		! echo "$output" | grep -Eiq 'token|password|bearer'
	done
}

@test "health succeeds when dependencies are healthy" {
	fake_bin "$TMPDIR_TEST/bin-ok" "$REPO_ROOT/host/runtimes/paseo/fixtures/paseo-ls-idle.json" reachable 0 0
	export PATH="$TMPDIR_TEST/bin-ok:$PATH"
	for dir in "$RUNTIMES"/*; do
		[[ -d "$dir" ]] || continue
		SECONDS=0
		run "$dir/health.sh"
		[ "$status" -eq 0 ]
		[ "$SECONDS" -lt 5 ]
	done
}

@test "health fails when dependencies fail (non-template runtimes)" {
	fake_bin "$TMPDIR_TEST/bin-fail" "" unreachable 1 1
	export PATH="$TMPDIR_TEST/bin-fail:$PATH"
	for dir in "$RUNTIMES"/*; do
		[[ -d "$dir" ]] || continue
		[[ "$(basename "$dir")" == "_template" ]] && continue
		run "$dir/health.sh"
		[ "$status" -ne 0 ]
	done
}

@test "shellcheck is clean for runtime scripts" {
	command -v shellcheck >/dev/null 2>&1 || skip "shellcheck not installed"
	for dir in "$RUNTIMES"/*; do
		[[ -d "$dir" ]] || continue
		shellcheck "$dir"/*.sh
		if compgen -G "$dir/lib/*.sh" >/dev/null; then
			shellcheck "$dir"/lib/*.sh
		fi
	done
}

@test "runtime units require and track the persistent home mount" {
 for dir in "$RUNTIMES"/*; do
  [[ -d "$dir" ]] || continue
  unit="$dir/runtime.service"
  grep -qx 'RequiresMountsFor=/home/agent' "$unit"
  grep -qx 'ConditionPathIsMountPoint=/home/agent' "$unit"
  grep -qx 'BindsTo=home-agent.mount' "$unit"
  grep '^After=' "$unit" | grep -qw home-agent.mount
  grep '^After=' "$unit" | grep -qw agent-host-secrets.service
  grep -qx 'Requires=agent-host-secrets.service' "$unit"
 done
 grep -qx 'NoNewPrivileges=true' "$RUNTIMES/paseo/runtime.service"
 grep -qx 'ProtectSystem=full' "$RUNTIMES/paseo/runtime.service"
}

@test "optional handoff adapter is executable and rejects empty input" {
	for dir in "$RUNTIMES"/*; do
		[[ -d "$dir" && -e "$dir/handoff.sh" ]] || continue
		[ -x "$dir/handoff.sh" ]
		[[ "$(head -n1 "$dir/handoff.sh")" == '#!/usr/bin/env bash' ]]
		run ! "$dir/handoff.sh" </dev/null
	done
}
