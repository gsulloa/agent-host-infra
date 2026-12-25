#!/usr/bin/env bats
# The repository is public and must not name the private organization behind
# the optional agents pipeline. Allowed: the three interface constants in
# host/core/lib/pipeline.sh (checked below) and the historical plans in
# .claude/plans (removed by #31). Only versioned files (the Git index) are
# scanned: the operator keeps the real repository name in an ignored
# local.auto.tfvars, and untracked or ignored files must not break `make check`.
# The pattern is m[e]ki so this file does not match itself; planted samples are
# built at run time.
bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
	org=$(printf '%s%s' Me ki)
}

# `git grep` without --untracked searches tracked files only. rc 1 (no match) is
# clean; rc 0 lists the offending lines; >1 is an error.
private_refs() {
	git -C "$1" grep -I -n -i -e 'm[e]ki' -- . \
		':(exclude).claude/plans' ':(exclude)host/core/lib/pipeline.sh'
}
repo_is_clean() {
	local rc=0
	private_refs "$1" >/dev/null || rc=$?
	[ "$rc" -eq 1 ]
}

@test "no versioned file names the private organization" {
	run private_refs "$REPO_ROOT"
	[ "$status" -eq 1 ]
	[ -z "$output" ]
}

@test "pipeline.sh names it only in the three interface constants" {
	run git grep -h -I -i -e 'm[e]ki' -- host/core/lib/pipeline.sh
	[ "$status" -eq 0 ]
	[ "${#lines[@]}" -eq 3 ]
	[ "$(grep -cxE 'PIPELINE_HOME_DIRNAME=\.m[e]ki-pipeline' host/core/lib/pipeline.sh)" -eq 1 ]
	[ "$(grep -cxE 'PIPELINE_ENV_HOME=M[E]KI_PIPELINE_HOME' host/core/lib/pipeline.sh)" -eq 1 ]
	[ "$(grep -cxE 'PIPELINE_ENV_REMOTE=M[E]KI_PIPELINE_REMOTE' host/core/lib/pipeline.sh)" -eq 1 ]
}

@test "the scan detects planted versioned references in any case and honours only the documented exceptions" {
	tmp=$BATS_TEST_TMPDIR/r
	mkdir -p "$tmp/docs" "$tmp/host/core/lib" "$tmp/.claude/plans"
	git -C "$tmp" init -q
	printf 'clean\n' >"$tmp/docs/a.md"
	git -C "$tmp" add docs/a.md
	repo_is_clean "$tmp"
	printf 'x %s\n' "$(printf '%s' "$org" | tr '[:lower:]' '[:upper:]')" >"$tmp/docs/tracked.md"
	git -C "$tmp" add docs/tracked.md
	run ! repo_is_clean "$tmp"
	git -C "$tmp" rm -q -f --cached docs/tracked.md && rm "$tmp/docs/tracked.md"
	printf '%s\n' "$org" >"$tmp/.claude/plans/old.md"
	printf 'X=.%s\n' "$org" >"$tmp/host/core/lib/pipeline.sh"
	git -C "$tmp" add .claude/plans/old.md host/core/lib/pipeline.sh
	repo_is_clean "$tmp"
}

@test "untracked and ignored files with the forbidden string do not fail the scan" {
	tmp=$BATS_TEST_TMPDIR/u
	mkdir -p "$tmp/envs/prod"
	git -C "$tmp" init -q
	printf '*.tfvars\n' >"$tmp/.gitignore"
	printf 'clean\n' >"$tmp/a.md"
	git -C "$tmp" add .gitignore a.md
	printf 'agents_pipeline_repo = "%s/agents-pipeline"\n' "$org" >"$tmp/envs/prod/local.auto.tfvars"
	git -C "$tmp" check-ignore -q envs/prod/local.auto.tfvars
	printf 'scratch %s\n' "$org" >"$tmp/notes.md"
	run git -C "$tmp" ls-files --error-unmatch notes.md
	[ "$status" -ne 0 ]
	repo_is_clean "$tmp"
	git -C "$tmp" add notes.md
	run ! repo_is_clean "$tmp"
}

@test "the committed bundle and tfvars do not configure a pipeline repository" {
	grep -qx 'AGENTS_PIPELINE_REPO=' host/versions.env
	run ! grep -qE '^AGENTS_PIPELINE_REPO=.' host/versions.env
	run ! grep -q 'agents_pipeline_repo' envs/prod/terraform.tfvars
	git check-ignore -q envs/prod/local.auto.tfvars
	grep -q 'optional_config_parameters' modules/host/ssm.tf
	grep -q 'merge(local.config_parameters, local.optional_config_parameters, local.volume_parking_parameters)' modules/host/ssm.tf
}
