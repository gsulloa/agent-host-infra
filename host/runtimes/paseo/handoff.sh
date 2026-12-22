#!/usr/bin/env bash
# Optional handoff adapter: create a checkout-branch workspace for a branch that
# is already prepared on the host and start an agent in it without waiting.
#
#   handoff.sh --dir <abs path under /home/agent> --branch <b> --title <t> [--provider <p>]
#   stdin:  the prompt (at most 24576 bytes)
#   stdout: {"workspaceId":"...","agentId":"..."}  (one line)
#   exit:   0 ok, 2 usage/input, 3 workspace, 4 agent (stdout carries workspaceId)
#
# Runs as the agent user against the local daemon socket. It never reads the
# daemon password and never pairs, adds hosts or prints the prompt.
set -euo pipefail

PROMPT_MAX=24576

usage() {
	printf 'Uso: %s --dir DIR --branch B --title T [--provider P] < prompt\n' "${0##*/}" >&2
	exit 2
}

valid_id() { [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$ ]]; }

dir='' branch='' title='' provider=''
while (($#)); do
	(($# >= 2)) || usage
	case "$1" in
	--dir) dir=$2 ;;
	--branch) branch=$2 ;;
	--title) title=$2 ;;
	--provider) provider=$2 ;;
	*) usage ;;
	esac
	shift 2
done

[[ "$dir" == /* && "$dir" != *..* && "$dir" =~ ^/[A-Za-z0-9_.+/-]{1,255}$ && -d "$dir" ]] || usage
[[ "$branch" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$ ]] || usage
case "$branch" in
*..* | *//* | */.* | *'@{'* | */ | *. | *.lock) usage ;;
esac
[[ "$title" =~ ^[A-Za-z0-9][A-Za-z0-9\ ._:/#-]{0,79}$ ]] || usage
[[ -z "$provider" || "$provider" =~ ^[a-z][a-z0-9-]{0,31}(/[A-Za-z0-9][A-Za-z0-9._:-]{0,63})?$ ]] || usage

prompt=$(head -c $((PROMPT_MAX + 1)))
if [[ -z "${prompt//[[:space:]]/}" || ${#prompt} -gt $PROMPT_MAX ]]; then
	exit 2
fi

export PASEO_HOME=${PASEO_HOME:-$HOME/.paseo}
command -v paseo >/dev/null 2>&1 || exit 3
command -v jq >/dev/null 2>&1 || exit 3

ws_json=$(paseo workspace create --isolation worktree --mode checkout-branch \
	--branch "$branch" --path "$dir" --title "$title" --json 2>/dev/null) || exit 3
wsid=$(jq -r '.workspaceId // empty' <<<"$ws_json" 2>/dev/null || true)
valid_id "$wsid" || exit 3

args=(run --workspace "$wsid" --no-wait --title "$title" --json)
[[ -z "$provider" ]] || args+=(--provider "$provider")
# The prompt follows `--` so a briefing that starts with a dash is not an option.
run_json=$(paseo "${args[@]}" -- "$prompt" 2>/dev/null) || run_json=''
agent=$(jq -r '.agentId // empty' <<<"$run_json" 2>/dev/null || true)
if ! valid_id "$agent"; then
	jq -cn --arg w "$wsid" '{workspaceId: $w}'
	exit 4
fi
jq -cn --arg w "$wsid" --arg a "$agent" '{workspaceId: $w, agentId: $a}'
