#!/usr/bin/env bash
# Handoff helpers: no actions at source time. Arguments are data, never shell.
# Everything here runs as the agent user over HTTPS and only ever moves refs
# forward; working trees are never touched.
_handoff_lib_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091
# shellcheck source=setup.sh
source "$_handoff_lib_dir/setup.sh"
# shellcheck disable=SC1091
# shellcheck source=pipeline.sh
source "$_handoff_lib_dir/pipeline.sh"

HANDOFF_T_CLONE=240 HANDOFF_T_FETCH=60

# Protocol line for failures: stdout carries exactly one line, diagnostics go
# to stderr. Always returns 1.
handoff_error() {
	if [[ -n "${2:-}" ]]; then
		printf 'handoff-error-v1 %s %s\n' "$1" "$2"
	else
		printf 'handoff-error-v1 %s\n' "$1"
	fi
	return 1
}

handoff_valid_id() { [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$ ]]; }

handoff_valid_branch() {
	local b=${1:-}
	[[ "$b" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$ ]] || return 1
	case "$b" in
	*..* | *//* | */.* | *'@{'* | */ | *. | *.lock) return 1 ;;
	esac
	git check-ref-format --branch "$b" >/dev/null 2>&1
}

handoff_valid_provider() {
	[[ "${1:-}" =~ ^[a-z][a-z0-9-]{0,31}(/[A-Za-z0-9][A-Za-z0-9._:-]{0,63})?$ ]]
}

handoff_valid_title() {
	[[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9\ ._:/#-]{0,79}$ ]]
}

# Args: repo branch commit provider title. An empty provider is allowed.
handoff_validate() {
	local repo=$1 branch=$2 commit=$3 provider=$4 title=$5 normalized
	normalized=$(setup_repo "$repo") || return 1
	[[ "$normalized" == "$repo" ]] || return 1
	handoff_valid_branch "$branch" || return 1
	[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || return 1
	[[ -z "$provider" ]] || handoff_valid_provider "$provider" || return 1
	handoff_valid_title "$title"
}

# Print the clone path, cloning over HTTPS when it is missing. On failure print
# the protocol error line and return 1. Clone progress goes to stderr.
# Args: home slug
handoff_ensure_clone() {
	local home=$1 slug=$2 dest url rc=0
	dest="$home/worktrees/$slug"
	setup_home_path "$home" "$dest" || {
		handoff_error unsafe-path
		return 1
	}
	if [[ ! -e "$dest" ]]; then
		# `timeout` cannot wrap a function, so run it in a child shell that
		# loads the setup helpers unless the function was exported already.
		# shellcheck disable=SC2016
		timeout -k 10s "$HANDOFF_T_CLONE" bash -c \
			'declare -F setup_clone >/dev/null || source "$1"; setup_clone "$2" "$3"' \
			_ "$_handoff_lib_dir/setup.sh" "$home" "$slug" >&2 || rc=$?
		if ((rc != 0)) || [[ ! -d "$dest/.git" ]]; then
			handoff_error clone-failed
			return 1
		fi
	fi
	if [[ ! -d "$dest" || ! -d "$dest/.git" || -L "$dest/.git" ]]; then
		handoff_error unsafe-path
		return 1
	fi
	url=$(git -C "$dest" config --get remote.origin.url 2>/dev/null) || url=''
	pipeline_origin_ok "$url" "$slug" || {
		handoff_error foreign-origin
		return 1
	}
	printf '%s\n' "$dest"
}

# Make refs/heads/<branch> point at <commit> by fast-forward only, without
# touching any working tree. Prints a protocol error line on failure.
# Args: dest branch commit
handoff_prepare_branch() {
	local dest=$1 branch=$2 commit=$3 rc=0 old line
	timeout -k 5s "$HANDOFF_T_FETCH" git -C "$dest" fetch --no-tags origin \
		"+refs/heads/$branch:refs/remotes/origin/$branch" >&2 || rc=$?
	if ((rc != 0)); then
		rc=0
		timeout -k 5s "$HANDOFF_T_FETCH" git -C "$dest" ls-remote --exit-code origin \
			"refs/heads/$branch" >/dev/null 2>&1 || rc=$?
		if ((rc == 2)); then
			handoff_error branch-not-on-remote
		else
			handoff_error fetch-failed
		fi
		return 1
	fi
	[[ "$(git -C "$dest" rev-parse --verify --quiet "refs/remotes/origin/$branch" 2>/dev/null)" == "$commit" ]] || {
		handoff_error commit-mismatch
		return 1
	}
	# A branch checked out anywhere (including the main checkout) would make
	# the runtime silently create another branch name.
	while IFS= read -r line; do
		if [[ "$line" == "branch refs/heads/$branch" ]]; then
			handoff_error branch-in-use
			return 1
		fi
	done < <(git -C "$dest" worktree list --porcelain)
	if old=$(git -C "$dest" rev-parse --verify --quiet "refs/heads/$branch" 2>/dev/null); then
		if [[ "$old" == "$commit" ]]; then
			return 0
		fi
		if git -C "$dest" merge-base --is-ancestor "$old" "$commit" 2>/dev/null; then
			git -C "$dest" update-ref "refs/heads/$branch" "$commit" "$old" || {
				handoff_error fetch-failed
				return 1
			}
			return 0
		fi
		handoff_error branch-diverged
		return 1
	fi
	git -C "$dest" branch --track -- "$branch" "refs/remotes/origin/$branch" >&2 || {
		handoff_error fetch-failed
		return 1
	}
}

# Args: workspace-id agent-id
handoff_result() {
	if handoff_valid_id "${1:-}" && handoff_valid_id "${2:-}"; then
		printf 'handoff-result-v1 %s %s\n' "$1" "$2"
	else
		handoff_error result-invalid
	fi
}
