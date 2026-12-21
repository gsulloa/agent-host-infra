#!/usr/bin/env bash
# Setup helpers: no actions at source time. Arguments are data, never shell.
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
	[[ "$(git -C "$home/.nvm" rev-parse HEAD)" == "$commit" ]] || {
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
	local result=0
	set -m
	"$@" <&0 &
	child=$!
	fg || result=$?
	# Used by the supervisor EXIT/signal trap.
	# shellcheck disable=SC2034
	child=''
	return "$result"
}
