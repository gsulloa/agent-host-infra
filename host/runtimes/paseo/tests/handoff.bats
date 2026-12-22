#!/usr/bin/env bats
# Handoff adapter against a fake Paseo CLI. No daemon, network or root.

bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../../../.." && pwd)
	ADAPTER="$REPO_ROOT/host/runtimes/paseo/handoff.sh"
	TMPDIR_TEST=$(mktemp -d)
	mkdir -p "$TMPDIR_TEST/home" "$TMPDIR_TEST/bin" "$TMPDIR_TEST/work"
	cp "$REPO_ROOT/tests/fixtures/paseo/paseo" "$TMPDIR_TEST/bin/paseo"
	export PASEO_HOME="$TMPDIR_TEST/home"
	export FAKE_PASEO_CALLS="$TMPDIR_TEST/calls"
	export PATH="$TMPDIR_TEST/bin:$PATH"
	unset FAKE_PASEO_FAIL FAKE_PASEO_WS_JSON FAKE_PASEO_RUN_JSON
	DIR="$TMPDIR_TEST/work"
}

teardown() {
	rm -rf "$TMPDIR_TEST"
}

call_count() { if [[ -f "$FAKE_PASEO_CALLS" ]]; then wc -l <"$FAKE_PASEO_CALLS" | tr -d ' '; else echo 0; fi; }

@test "happy path creates a checkout-branch workspace and a no-wait agent" {
	run --separate-stderr "$ADAPTER" --dir "$DIR" --branch feat/x --title 'handoff feat/x' --provider claude/opus <<<'do the work'
	[ "$status" -eq 0 ]
	echo "$output" | jq -e '.workspaceId == "ws_fake01" and .agentId == "agent_fake01"'
	[ "$(echo "$output" | wc -l | tr -d ' ')" -eq 1 ]
	[ "$(call_count)" -eq 2 ]
	jq -es --arg dir "$DIR" '
		.[0] == ["workspace","create","--isolation","worktree","--mode","checkout-branch","--branch","feat/x","--path",$dir,"--title","handoff feat/x","--json"] and
		.[1] == ["run","--workspace","ws_fake01","--no-wait","--title","handoff feat/x","--json","--provider","claude/opus","--","do the work"]' "$FAKE_PASEO_CALLS"
}

@test "a prompt that looks like an option stays after the separator" {
	run "$ADAPTER" --dir "$DIR" --branch feat/x --title t <<<'--provider evil'
	[ "$status" -eq 0 ]
	jq -es '.[1][-2] == "--" and .[1][-1] == "--provider evil"' "$FAKE_PASEO_CALLS"
}

@test "without a provider run gets no provider flag" {
	run "$ADAPTER" --dir "$DIR" --branch feat/x --title t <<<'go status ls'
	[ "$status" -eq 0 ]
	jq -es '(.[1] | index("--provider")) == null' "$FAKE_PASEO_CALLS"
}

@test "empty or oversized prompts are rejected without calling Paseo" {
	run "$ADAPTER" --dir "$DIR" --branch feat/x --title t </dev/null
	[ "$status" -eq 2 ]
	run "$ADAPTER" --dir "$DIR" --branch feat/x --title t <<<'   '
	[ "$status" -eq 2 ]
	head -c 24577 /dev/zero | tr '\0' a >"$TMPDIR_TEST/big"
	run "$ADAPTER" --dir "$DIR" --branch feat/x --title t <"$TMPDIR_TEST/big"
	[ "$status" -eq 2 ]
	[ "$(call_count)" -eq 0 ]
}

@test "invalid arguments are rejected without calling Paseo" {
	run "$ADAPTER" --dir relative --branch feat/x --title t <<<go
	[ "$status" -eq 2 ]
	run "$ADAPTER" --dir "$DIR/../work" --branch feat/x --title t <<<go
	[ "$status" -eq 2 ]
	run "$ADAPTER" --dir "$TMPDIR_TEST/missing" --branch feat/x --title t <<<go
	[ "$status" -eq 2 ]
	run "$ADAPTER" --dir "$DIR" --branch -x --title t <<<go
	[ "$status" -eq 2 ]
	run "$ADAPTER" --dir "$DIR" --branch 'x;id' --title t <<<go
	[ "$status" -eq 2 ]
	run "$ADAPTER" --dir "$DIR" --branch feat/x --title "it's" <<<go
	[ "$status" -eq 2 ]
	run "$ADAPTER" --dir "$DIR" --branch feat/x --title t --provider 'Bad Provider' <<<go
	[ "$status" -eq 2 ]
	run "$ADAPTER" --dir "$DIR" --branch feat/x --title t --bogus x <<<go
	[ "$status" -eq 2 ]
	[ "$(call_count)" -eq 0 ]
}

@test "workspace failure or a result without an id exits 3 and never runs an agent" {
	FAKE_PASEO_FAIL=workspace run "$ADAPTER" --dir "$DIR" --branch feat/x --title t <<<go
	[ "$status" -eq 3 ]
	FAKE_PASEO_WS_JSON='{"status":"ok"}' run "$ADAPTER" --dir "$DIR" --branch feat/x --title t <<<go
	[ "$status" -eq 3 ]
	FAKE_PASEO_WS_JSON='{"workspaceId":"a b;c"}' run "$ADAPTER" --dir "$DIR" --branch feat/x --title t <<<go
	[ "$status" -eq 3 ]
	jq -es 'all(.[]; .[0] != "run")' "$FAKE_PASEO_CALLS"
}

@test "agent failure exits 4 and reports only the workspace" {
	FAKE_PASEO_FAIL=run run --separate-stderr "$ADAPTER" --dir "$DIR" --branch feat/x --title t <<<go
	[ "$status" -eq 4 ]
	[ "$output" = '{"workspaceId":"ws_fake01"}' ]
	FAKE_PASEO_RUN_JSON='{"status":"running"}' run --separate-stderr "$ADAPTER" --dir "$DIR" --branch feat/x --title t <<<go
	[ "$status" -eq 4 ]
	[ "$output" = '{"workspaceId":"ws_fake01"}' ]
}

@test "the prompt never reaches the output and no pairing commands run" {
	run "$ADAPTER" --dir "$DIR" --branch feat/x --title t <<<'PROMPT_CANARY_36'
	[ "$status" -eq 0 ]
	[[ "$output" != *PROMPT_CANARY_36* ]]
	jq -es 'length > 0 and all(.[]; .[0] == "workspace" or .[0] == "run")' "$FAKE_PASEO_CALLS"
	jq -es 'all(.[]; (index("pair") == null) and (index("daemon") == null))' "$FAKE_PASEO_CALLS"
	# The prompt is the only argument that may carry the briefing text.
	jq -es 'all(.[]; . as $a | ($a[-1] == "PROMPT_CANARY_36") or (all($a[]; . != "PROMPT_CANARY_36")))' "$FAKE_PASEO_CALLS"
	run ! grep -En 'daemon pair|host add|PASEO_PASSWORD' "$ADAPTER"
}
