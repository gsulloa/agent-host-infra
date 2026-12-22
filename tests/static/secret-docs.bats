#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
	cd "$REPO_ROOT"
}

# Lines with a comment inside ```sh/```bash blocks: zsh without
# interactivecomments passes "# ..." as arguments when pasted.
comment_lines() {
	awk '/^[[:space:]]*```(sh|bash)[[:space:]]*$/ {f=1; next} /^[[:space:]]*```/ {f=0} f && /(^|[[:space:]])#/ {print FILENAME ":" FNR ": " $0}' "$@"
}

extract_helper() {
	awk '/^ *put_agent_secret\(\) \($/,/^ *\)$/' docs/operations.md >"$1"
}

prepare_fake_aws() {
	mkdir -p "$BATS_TEST_TMPDIR/bin"
	cp tests/fixtures/secrets/aws "$BATS_TEST_TMPDIR/bin/aws"
	export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
	export FAKE_AWS_LOG="$BATS_TEST_TMPDIR/aws.log"
	export FAKE_AWS_PATHS="$BATS_TEST_TMPDIR/aws.paths"
	export FAKE_AWS_NAMES='/agent-host/(common/(gh_token|claude_code_oauth_token|anthropic_api_key|openai_api_key)|remote-start/token|runtime/[a-z0-9-]+/[a-z0-9_]+)'
	: >"$FAKE_AWS_LOG"
	: >"$FAKE_AWS_PATHS"
	shells=(bash)
	if command -v zsh >/dev/null 2>&1; then shells+=(zsh); fi
}

no_leftovers() {
	[ -s "$FAKE_AWS_PATHS" ] || return 1
	local p
	while IFS= read -r p; do
		[ ! -e "$p" ] || return 1
	done <"$FAKE_AWS_PATHS"
}

@test "no guide or script passes a secret with --value or reads JSON from /dev/stdin" {
	run git grep --untracked -nE -e '--value' -- . ':(exclude)tests'
	offending=$(printf '%s\n' "$output" | grep -v 'systemctl show .*--value' | grep -v '^$' || true)
	[ -z "$offending" ]
	[[ "$output" == *'systemctl show'* ]]
	run git grep --untracked -nF -e 'file:///dev/stdin' -- . ':(exclude)tests'
	[ "$status" -eq 1 ]
}

@test "secret guides use the documented helpers instead of inline put-parameter" {
	for f in README.md docs/deployment.md envs/prod/README.md docs/remote-start.md modules/remote_start/README.md; do
		grep -qF 'put_agent_secret' "$f"
		run grep -c 'aws ssm put-parameter' "$f"
		[ "$output" = 0 ]
	done
	[ "$(grep -c 'aws ssm put-parameter' docs/operations.md)" -eq 1 ]
	grep -qF 'put_agent_secret() (' docs/operations.md
	grep -qF 'put_agent_secret /agent-host/remote-start/token --generate' docs/remote-start.md
}

@test "pasteable shell blocks in the secret guides and READMEs have no comments" {
	printf '```sh\nfoo   # bar\n```\n' >"$BATS_TEST_TMPDIR/s.md"
	run comment_lines "$BATS_TEST_TMPDIR/s.md"
	[ -n "$output" ]
	run comment_lines docs/control-app.md docs/remote-start.md docs/deployment.md docs/development.md README.md envs/prod/README.md
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	helper="$BATS_TEST_TMPDIR/helper.sh"
	extract_helper "$helper"
	[ -s "$helper" ]
	run grep -nE '(^|[[:space:]])#' "$helper"
	[ "$status" -eq 1 ]
}

@test "put_agent_secret works in bash and zsh without argv, pager, clobbering or leftovers" {
	command -v openssl >/dev/null 2>&1 || skip "openssl not installed"
	command -v python3 >/dev/null 2>&1 || skip "python3 not installed"
	helper="$BATS_TEST_TMPDIR/helper.sh"
	extract_helper "$helper"
	[ -s "$helper" ]
	grep -q 'put-parameter' "$helper"
	grep -qF '>|"$tmp"' "$helper"
	[ "$(grep -c '' "$helper")" -ge 30 ]
	prepare_fake_aws

	for sh in "${shells[@]}"; do
		secret=fake-token-for-tests-0000
		: >"$FAKE_AWS_LOG"
		: >"$FAKE_AWS_PATHS"
		run "$sh" -c 'source "$1"; put_agent_secret /agent-host/common/gh_token' _ "$helper" <<<"$secret"
		[ "$status" -eq 0 ]
		[[ "$output" == *2 ]]
		[[ "$output" != *"$secret"* ]]
		grep -qxF "ok /agent-host/common/gh_token ${#secret}" "$FAKE_AWS_LOG"
		no_leftovers

		: >"$FAKE_AWS_LOG"
		: >"$FAKE_AWS_PATHS"
		run "$sh" -c 'source "$1"; put_agent_secret /agent-host/remote-start/token --generate' _ "$helper"
		[ "$status" -eq 0 ]
		[ "$output" = 2 ]
		grep -qxF 'ok /agent-host/remote-start/token 64' "$FAKE_AWS_LOG"
		no_leftovers

		: >"$FAKE_AWS_LOG"
		: >"$FAKE_AWS_PATHS"
		run "$sh" -c 'source "$1"; put_agent_secret /agent-host/runtime/paseo/daemon_password --placeholder' _ "$helper"
		[ "$status" -eq 0 ]
		grep -qxF 'ok /agent-host/runtime/paseo/daemon_password 10' "$FAKE_AWS_LOG"
		no_leftovers

		: >"$FAKE_AWS_LOG"
		: >"$FAKE_AWS_PATHS"
		run "$sh" -c 'set -o noclobber; source "$1"; put_agent_secret /agent-host/remote-start/token --generate' _ "$helper"
		[ "$status" -eq 0 ]
		grep -qxF 'ok /agent-host/remote-start/token 64' "$FAKE_AWS_LOG"
		no_leftovers

		: >"$FAKE_AWS_PATHS"
		FAKE_AWS_RC=255 run "$sh" -c 'source "$1"; put_agent_secret /agent-host/remote-start/token --generate' _ "$helper"
		[ "$status" -ne 0 ]
		no_leftovers
	done
}

@test "put_agent_secret rejects unknown names, bad values and bad usage before calling aws" {
	command -v openssl >/dev/null 2>&1 || skip "openssl not installed"
	command -v python3 >/dev/null 2>&1 || skip "python3 not installed"
	helper="$BATS_TEST_TMPDIR/helper.sh"
	extract_helper "$helper"
	[ -s "$helper" ]
	prepare_fake_aws

	for sh in "${shells[@]}"; do
		for name in /agent-host/control/token /agent-host/runtime/../x /agent-host/runtime/Paseo/x /agent-host/common/other /etc/x; do
			run "$sh" -c 'source "$1"; put_agent_secret "$2"' _ "$helper" "$name" <<<'valid-value-123'
			[ "$status" -eq 2 ]
			[ ! -s "$FAKE_AWS_PATHS" ]
			[ ! -s "$FAKE_AWS_LOG" ]
		done
		run "$sh" -c 'source "$1"; put_agent_secret /agent-host/common/gh_token --bogus' _ "$helper"
		[ "$status" -eq 2 ]
		[ ! -s "$FAKE_AWS_PATHS" ]
		[ ! -s "$FAKE_AWS_LOG" ]

		for bad in 'bad"value-123' 'with space 123' abc REPLACE_ME ''; do
			run "$sh" -c 'source "$1"; put_agent_secret /agent-host/common/gh_token' _ "$helper" <<<"$bad"
			[ "$status" -eq 1 ]
			[[ "$output" != *'bad"value'* ]]
			[ ! -s "$FAKE_AWS_PATHS" ]
			[ ! -s "$FAKE_AWS_LOG" ]
		done
		run "$sh" -c 'source "$1"; put_agent_secret /agent-host/common/gh_token' _ "$helper" </dev/null
		[ "$status" -eq 1 ]
		[ ! -s "$FAKE_AWS_PATHS" ]
		[ ! -s "$FAKE_AWS_LOG" ]
	done
}
