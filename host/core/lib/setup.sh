#!/usr/bin/env bash
# Setup helpers: no actions at source time. Arguments are data, never shell.
# shellcheck disable=SC1091
# shellcheck source=debpin.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/debpin.sh"
setup_tty() { [[ -t 0 && -t 1 && -t 2 ]]; }
setup_text() { [[ -n "$1" && ! "$1" =~ [[:cntrl:]] ]]; }

setup_choice() {
	local answer
	while true; do
		printf '%s [e=ejecutar, s=omitir, q=salir]: ' "$1"
		IFS= read -r answer || return 130
		case "$answer" in
		e | E) return 0 ;;
		s | S | '') return 2 ;;
		q | Q) return 130 ;;
		esac
	done
}

# Root tool pin check: exact match, or for apt-managed git the same upstream
# with an equal or newer Ubuntu revision. Never suggests a downgrade.
setup_tool_pinned() {
	local name=$1 current=$2 wanted=$3
	[[ -n "$current" ]] || return 1
	[[ "$current" != "$wanted" ]] || return 0
	[[ "$name" == git ]] && debpin_satisfied "$current" "$wanted"
}

# Root tool preparation: 0 execute, 2 skip, 3 deadline, 130 quit/EOF.
setup_timed_choice() {
	local seconds=$1 answer code=0
	[[ "$seconds" =~ ^[0-9]{1,4}$ ]] || return 3
	IFS= read -r -t "$seconds" answer || code=$?
	if ((code > 128)); then return 3; fi
	[[ "$code" == 0 ]] || return 130
	case "$answer" in e) return 0 ;; q) return 130 ;; *) return 2 ;; esac
}

setup_step() {
	local label=$1 action=$2 choice
	while true; do
		choice=0
		setup_choice "$label" || choice=$?
		case "$choice" in 2) return 2 ;; 130) return 130 ;; esac
		if "$action"; then return 0; fi
		printf 'Paso pendiente; puede reintentar u omitir.\n'
	done
}

# Refuse symlinks (including dangling ones) rather than editing outside HOME.
setup_home_path() {
	local root=$1 path=$2 part current
	[[ "$path" == "$root"/* && -d "$root" && ! -L "$root" ]] || return 1
	current=$root
	local relative=${path#"$root"/}
	while [[ -n "$relative" ]]; do
		part=${relative%%/*}
		[[ -n "$part" && "$part" != . && "$part" != .. ]] || return 1
		current+="/$part"
		[[ ! -L "$current" ]] || return 1
		[[ "$relative" == */* ]] || break
		relative=${relative#*/}
	done
}

# Git --global reads ~/.gitconfig and XDG git/config, and may write the latter
# when it exists without ~/.gitconfig. Validate both before reads or mutations.
setup_git_global_safe() {
	local home=$1 xdg=${XDG_CONFIG_HOME:-$1/.config} file
	xdg=${xdg%/}
	for file in "$home/.gitconfig" "$xdg/git/config"; do
		setup_home_path "$home" "$file" || return 1
		[[ ! -e "$file" || -f "$file" ]] || return 1
	done
	# The production environment is clean, but reject unsafe explicit overrides
	# too when helpers are invoked from an existing personal shell.
	if [[ -n "${GIT_CONFIG_GLOBAL+x}" ]]; then
		setup_home_path "$home" "$GIT_CONFIG_GLOBAL" || return 1
		[[ ! -e "$GIT_CONFIG_GLOBAL" || -f "$GIT_CONFIG_GLOBAL" ]] || return 1
	fi
}

# Result-channel data is only an internal correlation id, epoch and enum code.
# Callers supply fixed /run paths in production; tests use their own tmp dirs.
setup_request_id() { [[ "$1" =~ ^[a-f0-9]{32}$ ]]; }
setup_result_owned() {
	local path=$1 mode=$2
	[[ -e "$path" && ! -L "$path" ]] || return 1
	[[ "$(stat -c %u "$path" 2>/dev/null || stat -f %u "$path")" == "$(id -u)" &&
		"$(stat -c %a "$path" 2>/dev/null || stat -f %Lp "$path")" == "$mode" ]]
}
setup_result_remove() {
	local dir=$1
	rm -f "$dir/start" "$dir/result" "$dir/result.tmp"
	rmdir "$dir"
}
setup_result_begin() {
	local parent=$1 id=$2 now=$3 dir old start
	setup_request_id "$id" && [[ "$now" =~ ^[1-9][0-9]{0,9}$ ]] || return 1
	[[ ! -L "$parent" ]] || return 1
	if [[ ! -e "$parent" ]]; then install -d -m 0700 "$parent" || return 1; fi
	[[ -d "$parent" ]] && setup_result_owned "$parent" 700 || return 1
	# Uncollected metadata has no secrets. Reap only old, owned protocol dirs;
	# the 70-minute validity covers the one-hour run and ten minutes to collect.
	for old in "$parent"/*; do
		setup_request_id "${old##*/}" || continue
		if [[ ! -d "$old" || ! -f "$old/start" ]] || ! setup_result_owned "$old" 700 || ! setup_result_owned "$old/start" 600; then continue; fi
		start=$(cat "$old/start") || continue
		if [[ "$start" =~ ^[1-9][0-9]{0,9}$ ]] && ((now >= start && now - start > 4200)); then
			setup_result_remove "$old" || return 1
		fi
	done
	dir="$parent/$id"
	# No reuse, even if an old record has the same id.
	mkdir -m 0700 "$dir" || return 1
	printf '%s\n' "$now" >"$dir/start" || return 1
	chmod 0600 "$dir/start" || return 1
	printf '%s\n' "$dir"
}
setup_result_publish() {
	local dir=$1 id=$2 code=$3
	setup_request_id "$id" && [[ "${dir##*/}" == "$id" && -d "$dir" ]] && setup_result_owned "$dir" 700 || return 1
	case "$code" in 0 | 1 | 2 | 130) ;; *) code=1 ;; esac
	# Atomic publication happens after the supervisor has cleaned its own hold.
	(
		umask 077
		printf 'setup-result-v2:%s:%s\n' "$id" "$code" >"$dir/result.tmp"
	) || return 1
	mv "$dir/result.tmp" "$dir/result"
}
setup_result_take() {
	local parent=$1 id=$2 now=$3 dir start result
	setup_request_id "$id" && [[ "$now" =~ ^[1-9][0-9]{0,9}$ ]] || return 1
	dir="$parent/$id"
	[[ -d "$parent" && -d "$dir" && -f "$dir/start" && -f "$dir/result" ]] &&
		setup_result_owned "$parent" 700 && setup_result_owned "$dir" 700 &&
		setup_result_owned "$dir/start" 600 && setup_result_owned "$dir/result" 600 || return 1
	start=$(cat "$dir/start") || return 1
	[[ "$start" =~ ^[1-9][0-9]{0,9}$ ]] && ((now >= start && now - start <= 4200)) || return 1
	result=$(cat "$dir/result") || return 1
	case "$result" in "setup-result-v2:$id:0" | "setup-result-v2:$id:1" | "setup-result-v2:$id:2" | "setup-result-v2:$id:130") ;; *) return 1 ;; esac
	setup_result_remove "$dir" || return 1
	printf '%s\n' "$result"
}

setup_repo() {
	local value=$1 owner repo
	value=${value#https://github.com/}
	[[ "$value" =~ ^([A-Za-z0-9][A-Za-z0-9-]{0,38})/([A-Za-z0-9_][A-Za-z0-9_.-]{0,99})$ ]] || return 1
	owner=${BASH_REMATCH[1]}
	repo=${BASH_REMATCH[2]}
	repo=${repo%.git}
	[[ -n "$repo" && "$repo" != *..* && "$repo" != . ]] || return 1
	printf '%s/%s\n' "$owner" "$repo"
}

setup_clone() {
	local home=$1 input=$2 normalized owner repo dest
	normalized=$(setup_repo "$input") || {
		printf 'Repositorio inválido; use OWNER/REPO o HTTPS github.com.\n'; return 1
	}
	owner=${normalized%%/*}
	repo=${normalized#*/}
	dest="$home/worktrees/$owner/$repo"
	setup_home_path "$home" "$dest" || {
		printf 'Ruta con symlink o fuera del home; pendiente.\n'; return 1
	}
	if [[ -e "$dest" ]]; then
		printf 'Destino existente conservado.\n'; return 0
	fi
	mkdir -p "$home/worktrees/$owner" || return 1
	# Disallow local/ext/SSH protocols, including rewrites and HTTPS redirects.
	# No recursive submodules; no template hooks from user Git configuration.
	GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_COUNT=0 \
		GIT_ALLOW_PROTOCOL=https GIT_TERMINAL_PROMPT=0 git -c protocol.allow=never \
		-c protocol.https.allow=always -c http.followRedirects=false \
		-c core.hooksPath=/dev/null -c init.templateDir= \
		-c credential.https://github.com.helper= \
		-c 'credential.https://github.com.helper=!gh auth git-credential' \
		clone -- "https://github.com/$normalized.git" "$dest"
}

setup_profile() {
	local home=$1 file=$2
	setup_home_path "$home" "$file" || return 1
	if [[ -e "$file" && ! -f "$file" ]]; then return 1; fi
	if [[ -f "$file" ]] && grep -q '^# agent-host nvm$' "$file"; then
		# An incomplete/altered managed block needs human inspection.
		# shellcheck disable=SC2016
		grep -Fxq 'export NVM_DIR="$HOME/.nvm"' "$file" &&
			grep -Fxq '[ ! -s "$NVM_DIR/nvm.sh" ] || . "$NVM_DIR/nvm.sh" --no-use' "$file"
		return
	fi
	cat >>"$file" <<'PROFILE'

# agent-host nvm
export NVM_DIR="$HOME/.nvm"
[ ! -s "$NVM_DIR/nvm.sh" ] || . "$NVM_DIR/nvm.sh" --no-use
# end agent-host nvm
PROFILE
}

setup_nvm() (
	# Subshell: selecting a project Node cannot change the assistant's PATH.
	local home=$1 version=$2 commit=$3 node=$4 file
	[[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ && "$commit" =~ ^[a-f0-9]{40}$ && "$node" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
	for file in .nvm .npmrc .bashrc .profile .bash_profile .bash_login; do
		setup_home_path "$home" "$home/$file" || return 1
	done
	if [[ -f "$home/.npmrc" ]] && grep -Eiq '^[[:space:]]*(prefix|globalconfig)[[:space:]]*=' "$home/.npmrc"; then
		printf '.npmrc contiene prefix/globalconfig incompatible; revíselo sin borrarlo.\n'; return 1
	fi
	if [[ ! -e "$home/.nvm" ]]; then
		GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_COUNT=0 GIT_ALLOW_PROTOCOL=https \
			git -c core.hooksPath=/dev/null -c init.templateDir= clone --branch "$version" --depth 1 \
			-- https://github.com/nvm-sh/nvm.git "$home/.nvm" || return 1
	fi
	[[ -d "$home/.nvm/.git" && ! -L "$home/.nvm/.git" && -f "$home/.nvm/nvm.sh" ]] || return 1
	[[ "$(git -C "$home/.nvm" rev-parse --verify --quiet 'HEAD^{commit}')" == "$commit" ]] || {
		printf 'nvm ajeno o de otro pin; conservado.\n'; return 1
	}
	[[ -z "$(git -c core.fsmonitor=false -c core.hooksPath=/dev/null -C "$home/.nvm" status --porcelain --untracked-files=no)" ]] || return 1
	export NVM_DIR="$home/.nvm"
	# This source is controlled by the verified nvm Git commit, not user input.
	# shellcheck source=/dev/null
	source "$NVM_DIR/nvm.sh" --no-use || return 1
	if [[ "$(nvm version "$node")" != "v$node" ]]; then nvm install "$node" || return 1; fi
	setup_profile "$home" "$home/.bashrc" || return 1
	# Bash reads the first available login profile; do not shadow existing ones.
	file="$home/.profile"
	if [[ -f "$home/.bash_profile" ]]; then
		file="$home/.bash_profile"
	elif [[ -f "$home/.bash_login" ]]; then file="$home/.bash_login"; fi
	setup_profile "$home" "$file"
)

# A bounded lease is valid only for its original interval. No auto-renewal.
setup_lease_active() {
	local dir=$1 now=$2 start until
	[[ ! -L "$dir" && -d "$dir" && ! -L "$dir/start" && ! -L "$dir/until" ]] || return 1
	# Production root-owned files; tests run under their own uid in tmp dirs.
	[[ "$(stat -c %u "$dir" 2>/dev/null || stat -f %u "$dir")" == "$(id -u)" ]] || return 1
	start=$(cat "$dir/start" 2>/dev/null) || return 1
	until=$(cat "$dir/until" 2>/dev/null) || return 1
	[[ "$start" =~ ^[1-9][0-9]{0,9}$ && "$until" =~ ^[1-9][0-9]{0,9}$ && "$now" =~ ^[1-9][0-9]{0,9}$ ]] || return 1
	((start <= now && until > now && until > start && until - start <= 3600))
}

setup_lease_create() {
	local parent=$1 now=$2 dir
	install -d -m 0755 "$parent" || return 1
	dir=$(mktemp -d "$parent/session.XXXXXXXXXX") || return 1
	chmod 0755 "$dir" || return 1
	printf '%s\n' "$now" >"$dir/start"
	printf '%s\n' "$((now + 3600))" >"$dir/until.tmp"
	mv "$dir/until.tmp" "$dir/until"
	printf '%s\n' "$dir"
}

setup_lease_remove() {
	local dir=$1
	# Only the caller's exact mktemp directory; never hold-until or siblings.
	rm -f "$dir/start" "$dir/until"
	rmdir "$dir"
}

setup_agent_config_safe() {
	local config=$1 template=$2
	[[ -f "$template" && ! -L "$template" ]] || return 1
	jq -e '.Ssm.SessionLogsDestination == "none"' "$template" >/dev/null 2>&1 || return 1
	[[ -e "$config" ]] || return 0
	[[ -f "$config" && ! -L "$config" ]] || return 1
	jq -e --slurpfile defaults "$template" '
	 type == "object" and
	 ([paths | map(tostring) | join(".")] -
	  [$defaults[0] | paths | map(tostring) | join(".")] | length == 0) and
	 (if (.Ssm // {} | has("SessionLogsDestination")) then .Ssm.SessionLogsDestination == "none" else true end) and
	 ((.S3.LogBucket // "") == "") and ((.S3.LogKey // "") == "")
	' "$config" >/dev/null 2>&1 || return 1
}

# Fixed clean environment for the personal process; args are trusted bundle paths.
setup_personal_session() {
	local seconds=$1 entry=$2 diagnostics=$3 pending=$4
	exec timeout -k 5s "$seconds" runuser -u agent -- env -i \
		HOME=/home/agent USER=agent LOGNAME=agent SHELL=/bin/bash TERM=xterm-256color \
		PATH=/usr/local/bin:/usr/bin:/bin \
		/bin/bash --noprofile --norc "$entry" "$diagnostics" "$pending"
}

# Call only in the supervisor's controlling TTY. A distinct foreground process
# group lets timeout/signals reach the whole login/installer tree.
setup_foreground() {
	local result=0 monitor=0
	[[ $- != *m* ]] || monitor=1
	set -m
	"$@" <&0 &
	child=$!
	# fg prints the job's command text ("$@" 0<&0) on stdout; the job keeps
	# its own descriptors, so only that echo is discarded.
	fg >/dev/null || result=$?
	# Used by the supervisor EXIT/signal trap.
	# shellcheck disable=SC2034
	child=''
	# Restore job control so later background jobs print no notifications.
	((monitor)) || set +m
	return "$result"
}
