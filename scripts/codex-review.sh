#!/usr/bin/env bash
set -euo pipefail
if [[ $# != 1 || ! -s "$1" ]]; then
	printf 'Uso: bash scripts/codex-review.sh <handoff.md no vacío>\n' >&2
	exit 2
fi
case "$1" in
/*) handoff=$1 ;;
*) handoff="$PWD/$1" ;;
esac
if ! command -v claude >/dev/null 2>&1; then
	printf 'BLOCKED — QUESTIONS: instala/autentica Claude CLI o autoriza reviewer nativo.\n' >&2
	exit 1
fi
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# An explicit tool surface prevents inherited editing/MCP tools in this session.
claude --print --agent reviewer --model opus --permission-mode dontAsk --strict-mcp-config \
	--tools 'Read,Glob,Grep,Bash' \
	--allowedTools 'Read' 'Glob' 'Grep' \
	'Bash(git status *)' 'Bash(git diff *)' 'Bash(git log *)' 'Bash(git show *)' \
	'Bash(make check-strict)' 'Bash(gh issue view *)' 'Bash(gh pr view *)' \
	'Bash(gh pr diff *)' 'Bash(gh pr checks *)' 'Bash(gh pr comment *)' \
	--disallowedTools 'Write' 'Edit' 'Bash(git commit *)' 'Bash(git push *)' \
	'Bash(gh pr merge *)' 'Bash(gh pr create *)' 'Bash(aws *)' \
	'Bash(terraform apply *)' 'Bash(terraform destroy *)' 'Bash(terraform state *)' \
	'Bash(terraform import *)' \
	<"$handoff"
