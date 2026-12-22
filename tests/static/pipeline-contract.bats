#!/usr/bin/env bats
# Pipeline contract: plans stay local and their summary is recorded in the PR.

bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
	cd "$REPO_ROOT"
	PLANNERS=(.claude/agents/planner.md .codex/agents/planner.toml .opencode/agents/planner.md)
	CODERS=(.claude/agents/coder.md .codex/agents/coder.toml .opencode/agents/coder.md)
	REVIEWERS=(.claude/agents/reviewer.md .codex/agents/reviewer.toml .opencode/agents/reviewer.md)
}

# Shared role instructions: from "Lee CLAUDE.md" to the role's last line.
role_block() {
	awk '/^Lee CLAUDE\.md/ {f=1} f {print} f && /(BLOCKED — QUESTIONS:\.|archivos versionados\.)$/ {exit}' "$1"
}

# Resources with effect allow for one action in an OpenCode front matter.
opencode_allowed() {
	awk -v action="$2" '
		NR == 1 {next}
		/^---$/ {exit}
		$0 ~ "action: " action "$" {want=1; next}
		want && /resource:/ {res=$0; next}
		want && /effect:/ {if ($0 ~ /allow/) print res; want=0}
	' "$1" | sed 's/^ *resource: *//'
}

@test "no pipeline plan is tracked and the plans directory is ignored" {
	run git ls-files -- .claude/plans
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	grep -qxF '.claude/plans/' .gitignore
	git check-ignore -q .claude/plans/31-example.md
	git check-ignore -q .claude/plans/nested/notes.md
	run ! git check-ignore -q .claude/pipeline/new-contract.md
	run ! git check-ignore -q .claude/agents/new-role.md
}

@test "git grep --untracked skips ignored local plans" {
	local tmp="$BATS_TEST_TMPDIR/repo"
	mkdir -p "$tmp/.claude/plans"
	cp .gitignore "$tmp/.gitignore"
	cd "$tmp"
	git init -q .
	printf -- '--value local-plan\n' >.claude/plans/1-example.md
	printf -- '--value visible\n' >doc.md
	run git grep --untracked -nF -e '--value' -- .
	[ "$status" -eq 0 ]
	[[ "$output" == *doc.md* ]]
	[[ "$output" != *plans* ]]
}

@test "role instructions are identical in Claude, Codex and OpenCode" {
	local role ref f
	for role in planner coder reviewer; do
		ref=$(role_block ".claude/agents/$role.md")
		[ -n "$ref" ]
		for f in ".codex/agents/$role.toml" ".opencode/agents/$role.md"; do
			[ "$(role_block "$f")" = "$ref" ] || {
				echo "role block differs: $f"
				return 1
			}
		done
	done
	# Self-check: different roles must not compare equal.
	[ "$(role_block .claude/agents/planner.md)" != "$(role_block .claude/agents/coder.md)" ]
}

@test "planner contracts keep the plan local and end with a PR summary" {
	local f
	for f in "${PLANNERS[@]}"; do
		grep -qF 'Escribe únicamente el plan local `.claude/plans/<issue>-<slug>.md`' "$f"
		grep -qF '(ignorado por git; nunca se commitea)' "$f"
		grep -qF '`## Resumen para la PR`' "$f"
		grep -qF 'sin rutas locales, cuentas, perfiles ni emails' "$f"
	done
}

@test "coder contracts never stage the plan" {
	local f
	for f in "${CODERS[@]}"; do
		grep -qF 'nunca agregues `.claude/plans/` al índice (ni con -f)' "$f"
	done
}

@test "reviewer contracts check the plan summary and the absence of plans in the diff" {
	local f
	for f in "${REVIEWERS[@]}"; do
		grep -qF 'Comprueba que el resumen del plan en la PR coincida con el diff' "$f"
		grep -qF '`.claude/plans/` no esté en el diff' "$f"
	done
}

@test "pipeline docs record the plan summary in the PR body" {
	grep -qF 'plan local en `.claude/plans/<issue>-<slug>.md`' .claude/pipeline/PIPELINE.md
	grep -qF '(ignorado por git, nunca se commitea)' .claude/pipeline/PIPELINE.md
	grep -qF 'crea commits en su rama sin incluir el plan' .claude/pipeline/PIPELINE.md
	grep -qF 'PR draft con issue, resumen del plan' .claude/pipeline/PIPELINE.md
	grep -qxF '## Registro del plan' .claude/pipeline/PIPELINE.md
	grep -qF 'resumen del plan en el cuerpo' .claude/pipeline/CODEX.md
	grep -qF 'su resumen queda en la PR' AGENTS.md
	grep -qF 'su resumen queda en el cuerpo de la PR' CLAUDE.md
}

@test "OpenCode planner may edit only local plans and cannot commit" {
	local f=.opencode/agents/planner.md
	[ "$(opencode_allowed "$f" edit)" = '".claude/plans/*"' ]
	run opencode_allowed "$f" shell
	[[ "$output" != *'git add'* ]]
	[[ "$output" != *'git commit'* ]]
	grep -A1 -F 'resource: "git commit *"' "$f" | grep -qF 'effect: deny'
	# The reviewer has no edit permission at all.
	[ -z "$(opencode_allowed .opencode/agents/reviewer.md edit)" ]
}

@test "no tracked contract or doc asks to commit the plan" {
	run ! git grep -nE 'docs: add plan|git add( -f| --force)? +\.claude/plans' -- . \
		':(exclude)tests/static/pipeline-contract.bats'
}
