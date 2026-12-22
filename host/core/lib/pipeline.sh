#!/usr/bin/env bash
# Agents-pipeline helpers: no actions at source time. Arguments are data, never
# shell. Everything here runs as the agent user, never as root, and clones over
# HTTPS with that user's own gh session. Return codes of pipeline_prereqs and
# pipeline_install: 0 ready, 3 skipped by a prerequisite, 1 failure.
_pipeline_lib_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091
# shellcheck source=setup.sh
source "$_pipeline_lib_dir/setup.sh"

pipeline_say() { printf 'agents-pipeline: %s\n' "$*" >&2; }

# Internal time budget in seconds. The worst path (auth check, clone, bootstrap,
# verification) must stay below the 600 s outer limit of agent-host-pipeline,
# so the outer timeout never fires while an inner command still holds the lock.
PIPELINE_T_AUTH=20 PIPELINE_T_CLONE=240 PIPELINE_T_PULL=60
PIPELINE_T_BOOTSTRAP=240 PIPELINE_T_VERIFY=20

# Interface of the external pipeline, not ours to rename: its bin/bootstrap.sh,
# its runtime and the stubs in consumer repos resolve this directory under $HOME
# (or the first variable) and read the clone URL from the second. Moving the
# directory would orphan an existing install. Static tests allow these three
# lines and nothing else.
PIPELINE_HOME_DIRNAME=.meki-pipeline
PIPELINE_ENV_HOME=MEKI_PIPELINE_HOME
PIPELINE_ENV_REMOTE=MEKI_PIPELINE_REMOTE

pipeline_home() { printf '%s/%s\n' "$1" "$PIPELINE_HOME_DIRNAME"; }

# Run a long command under `timeout`, in the background, so that a SIGINT/SIGTERM/
# SIGHUP delivered to this shell reaches it at once (bash defers traps while a
# foreground child runs); timeout forwards it to the command and its group.
# This covers Ctrl-C in `make setup`, where SIGINT reaches the whole foreground
# group. The outer timeout of `agent-host-pipeline --provision` is covered by
# `mode_user`, which runs the refresh in its own process group and forwards the
# signal that runuser passes to it.
# The refresh lock fd is closed for the child so a process that detaches
# (e.g. `git gc --auto`) cannot keep the lock after we exit.
_pipeline_child=''
_pipeline_abort() {
	[[ -z "$_pipeline_child" ]] || kill -TERM "$_pipeline_child" 2>/dev/null || true
	[[ -z "$_pipeline_child" ]] || wait "$_pipeline_child" 2>/dev/null || true
	exit 130
}
_pipeline_run() {
	local secs=$1 rc=0
	shift
	trap _pipeline_abort INT TERM HUP
	if [[ -n "${_pipeline_lock_fd:-}" ]]; then
		timeout -k 5s "${secs}s" "$@" {_pipeline_lock_fd}>&- <&0 &
	else
		timeout -k 5s "${secs}s" "$@" <&0 &
	fi
	_pipeline_child=$!
	wait "$_pipeline_child" || rc=$?
	_pipeline_child=''
	trap - INT TERM HUP
	return "$rc"
}

# Bounded Git environment for this process tree only (gh, git, bootstrap.sh and
# node self-update inherit it). The user's ~/.gitconfig is never modified: the
# insteadOf rewrites and credential helper below live in GIT_CONFIG_* variables.
pipeline_git_env() {
	unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN GH_HOST
	export GIT_TERMINAL_PROMPT=0
	# Any SSH attempt fails at once instead of hanging on a missing key/host.
	export GIT_SSH_COMMAND=/bin/false
	export GIT_ALLOW_PROTOCOL=https
	export GH_PROMPT_DISABLED=1 GH_NO_UPDATE_NOTIFIER=1 GH_SPINNER_DISABLED=1 NO_COLOR=1
	export GIT_CONFIG_COUNT=6
	export GIT_CONFIG_KEY_0='url.https://github.com/.insteadOf' GIT_CONFIG_VALUE_0='git@github.com:'
	export GIT_CONFIG_KEY_1='url.https://github.com/.insteadOf' GIT_CONFIG_VALUE_1='ssh://git@github.com/'
	# The empty value resets any helper list inherited from other config files.
	export GIT_CONFIG_KEY_2='credential.https://github.com.helper' GIT_CONFIG_VALUE_2=''
	export GIT_CONFIG_KEY_3='credential.https://github.com.helper' GIT_CONFIG_VALUE_3='!gh auth git-credential'
	export GIT_CONFIG_KEY_4='core.hooksPath' GIT_CONFIG_VALUE_4=/dev/null
	export GIT_CONFIG_KEY_5='core.fsmonitor' GIT_CONFIG_VALUE_5=false
}

pipeline_repo_url() { printf 'https://github.com/%s.git\n' "$1"; }

# Only the configured repository is ours. URLs with userinfo, query strings,
# other owners, forks or mirrors are foreign and left untouched.
pipeline_origin_ok() {
	local url=$1 slug=$2 prefix suffix
	for prefix in https://github.com/ git@github.com: ssh://git@github.com/; do
		for suffix in '' .git; do
			[[ "$url" == "${prefix}${slug}${suffix}" ]] && return 0
		done
	done
	return 1
}

pipeline_prereqs() {
	local tool major
	[[ -n "${AGENTS_PIPELINE_REPO:-}" ]] || {
		pipeline_say 'no configurado (agents_pipeline_repo); omitido.'; return 3
	}
	for tool in node git gh timeout flock; do
		command -v "$tool" >/dev/null 2>&1 || {
			pipeline_say "falta $tool; omitido."; return 3
		}
	done
	major=$(node --version 2>/dev/null | sed -E 's/^v([0-9]+)\..*/\1/')
	if [[ ! "$major" =~ ^[0-9]+$ ]] || ((major < 20)); then
		pipeline_say 'se requiere Node >= 20; omitido.'
		return 3
	fi
	# Never print gh's output: it names the account and token source.
	_pipeline_run "$PIPELINE_T_AUTH" gh auth status --hostname github.com >/dev/null 2>&1 || {
		pipeline_say 'gh no autenticado; ejecute make setup.'; return 3
	}
}

# The raw remote.origin.url is read on purpose: `remote get-url` applies the
# insteadOf rewrites above and would hide an SSH URL stored in the repo config.

# Refresh a worktree the agent already owns. Never reset, stash, checkout or clean.
_pipeline_refresh() {
	local repo=$1
	if [[ -n "$(git -C "$repo" status --porcelain --untracked-files=no 2>/dev/null)" ]]; then
		pipeline_say 'aviso: pull omitido; cambios locales.'
		return 0
	fi
	if ! git -C "$repo" symbolic-ref -q HEAD >/dev/null 2>&1; then
		pipeline_say 'aviso: pull omitido; HEAD desacoplado.'
		return 0
	fi
	_pipeline_run "$PIPELINE_T_PULL" git -C "$repo" pull --ff-only --quiet ||
		pipeline_say 'aviso: pull omitido; no fast-forward o sin red.'
	return 0
}

_pipeline_clone() {
	local base=$1 repo=$2 slug=$3 tmp stale
	# Leftovers of an interrupted run; the lock guarantees they are not in use.
	for stale in "$base"/.repo-clone.*; do
		if [[ -d "$stale" && ! -L "$stale" ]]; then rm -rf -- "$stale"; fi
	done
	tmp=$(mktemp -d "$base/.repo-clone.XXXXXXXX") || return 1
	# Clone beside the target and rename: a partial clone never leaves repo/
	# behind, which would make bootstrap skip its own clone.
	if ! _pipeline_run "$PIPELINE_T_CLONE" gh repo clone "$slug" "$tmp/repo" -- --quiet; then
		rm -rf -- "$tmp"
		pipeline_say 'clone fallido.'
		return 1
	fi
	if [[ -e "$repo" || -L "$repo" ]] || ! mv "$tmp/repo" "$repo"; then
		rm -rf -- "$tmp"
		pipeline_say 'no se pudo colocar el clone.'
		return 1
	fi
	rmdir "$tmp" 2>/dev/null || true
}

_pipeline_install_locked() {
	local home=$1 slug=$2 base=$3 repo=$4 canonical origin target version expected reported
	canonical=$(pipeline_repo_url "$slug")
	if [[ ! -e "$repo" ]]; then
		_pipeline_clone "$base" "$repo" "$slug" || return 1
	else
		[[ -d "$repo" && -d "$repo/.git" && ! -L "$repo/.git" ]] || {
			pipeline_say 'repo existente no es un clon Git; revisión manual.'; return 1
		}
		origin=$(git -C "$repo" config --get remote.origin.url 2>/dev/null) || {
			pipeline_say 'repo sin origin; revisión manual.'; return 1
		}
		pipeline_origin_ok "$origin" "$slug" || {
			pipeline_say 'origin ajeno conservado; revisión manual.'; return 1
		}
		# Normalise to HTTPS before bootstrap.
		if [[ "$origin" != "$canonical" ]]; then
			git -C "$repo" remote set-url origin "$canonical" || return 1
		fi
		_pipeline_refresh "$repo"
	fi
	[[ -f "$repo/bin/bootstrap.sh" && ! -L "$repo/bin/bootstrap.sh" ]] || {
		pipeline_say 'falta bin/bootstrap.sh en el repo.'; return 1
	}
	(
		cd "$home" &&
			export "$PIPELINE_ENV_HOME=$base" "$PIPELINE_ENV_REMOTE=$canonical" &&
			_pipeline_run "$PIPELINE_T_BOOTSTRAP" bash "$repo/bin/bootstrap.sh"
	) || {
		pipeline_say 'bootstrap falló.'; return 1
	}
	# A future bootstrap could move origin back to SSH; keep it on HTTPS.
	origin=$(git -C "$repo" config --get remote.origin.url 2>/dev/null || true)
	if [[ "$origin" != "$canonical" ]]; then
		git -C "$repo" remote set-url origin "$canonical" || return 1
		pipeline_say 'aviso: origin restaurado a HTTPS.'
	fi
	target=$(readlink "$base/current" 2>/dev/null || true)
	[[ -L "$base/current" && "$target" =~ ^versions/v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
		pipeline_say 'current no apunta a versions/<versión>; revisión manual.'; return 1
	}
	# `brief pipeline` needs a consumer repo (exit 2 outside one) and writes into
	# it, so it is not a valid check here. `version` prints the release's own
	# VERSION file and needs no repo.
	expected=$(cat "$base/current/VERSION" 2>/dev/null || true)
	reported=$(cd "$home" && _pipeline_run "$PIPELINE_T_VERIFY" node "$base/current/bin/agents-pipeline.mjs" version 2>/dev/null) || reported=''
	[[ -n "$expected" && "${reported//[$'\r\n ']/}" == "${expected//[$'\r\n ']/}" ]] || {
		pipeline_say 'verificación (agents-pipeline version) falló.'; return 1
	}
	version=$(cat "$base/current/VERSION" 2>/dev/null || true)
	if [[ "$version" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
		pipeline_say "$version activo."
	else
		pipeline_say 'activo.'
	fi
	if command -v openspec >/dev/null 2>&1 && [[ -n "${OPENSPEC_VERSION:-}" ]]; then
		[[ "$(openspec --version 2>/dev/null | awk 'NR==1 {print $1}')" == "$OPENSPEC_VERSION" ]] ||
			pipeline_say "aviso: openspec no es ${OPENSPEC_VERSION}; lo instala root (make provision)."
	fi
}

pipeline_install() (
	umask 077
	local home=$1 slug base repo lock fd rc=0
	slug=$(setup_repo "${AGENTS_PIPELINE_REPO:-}") || {
		pipeline_say 'AGENTS_PIPELINE_REPO inválido.'; return 1
	}
	base=$(pipeline_home "$home") repo=$base/repo lock=$base/.agent-host-refresh.lock
	if ! setup_home_path "$home" "$base" || ! setup_home_path "$home" "$repo" ||
		! setup_home_path "$home" "$lock"; then
		pipeline_say 'ruta con symlink o fuera del home; pendiente.'
		return 1
	fi
	mkdir -p "$base" || return 1
	exec {fd}>"$lock" || return 1
	_pipeline_lock_fd=$fd
	flock -n "$fd" || {
		pipeline_say 'refresco en curso; omitido.'; return 3
	}
	_pipeline_install_locked "$home" "$slug" "$base" "$repo" || rc=$?
	return "$rc"
)

# Offline state for the setup summary: version | pendiente | deshabilitado.
pipeline_status() {
	local home=$1 version target base
	[[ -n "${AGENTS_PIPELINE_REPO:-}" ]] || {
		printf 'deshabilitado\n'; return 0
	}
	base=$(pipeline_home "$home")
	target=$(readlink "$base/current" 2>/dev/null || true)
	version=$(cat "$base/current/VERSION" 2>/dev/null || true)
	if [[ "$target" =~ ^versions/v?[0-9]+\.[0-9]+\.[0-9]+$ && "$version" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
		printf '%s\n' "$version"
	else
		printf 'pendiente\n'
	fi
}
