#!/usr/bin/env bash
# Ubuntu archive only. Never downgrade an existing installation silently.
set -euo pipefail

git_pin_from_ubuntu() {
	local package=$1
	apt-cache madison "$package" | awk -F'|' -v pin="$GIT_PACKAGE_VERSION" '
 {gsub(/^[ \t]+|[ \t]+$/, "", $2)}
 $2 == pin {
   found=1
   if ($3 !~ /https?:\/\/([a-z0-9.-]+\.)?(archive|security|ports)\.ubuntu\.com\/(ubuntu|ubuntu-ports)([ \t]|\/)/) bad=1
 }
 END {exit (!found || bad)}'
}

git_install_package() {
	local installed
	case "$(dpkg --print-architecture)" in amd64 | arm64) ;; *) return 1 ;; esac
	[[ "$GIT_PACKAGE_VERSION" =~ ^[0-9a-zA-Z.:+~-]+$ ]] || return 1
	installed=$(dpkg-query -W -f='${Version}' git 2>/dev/null || true)
	[[ "$installed" != "$GIT_PACKAGE_VERSION" ]] || return 0
	if [[ -n "$installed" ]] && dpkg --compare-versions "$installed" gt "$GIT_PACKAGE_VERSION"; then
		echo 'Newer Git installed; keep it or update the controlled pin, no downgrade' >&2
		return 1
	fi
	# apt verifies signed indexes. Refuse missing pins or a conflicting source
	# offering the same version; both Git and git-man must come from Ubuntu.
	apt-get update || return 1
	if ! git_pin_from_ubuntu git || ! git_pin_from_ubuntu git-man; then
		echo 'Controlled Git pin from Ubuntu unavailable or conflicting origin' >&2
		return 1
	fi
	DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
		"git=${GIT_PACKAGE_VERSION}" "git-man=${GIT_PACKAGE_VERSION}"
}

git_install_main() {
	# shellcheck disable=SC1091
	source /etc/os-release
	[[ "$ID" == ubuntu && "$VERSION_ID" == 24.04 ]] || {
		echo 'Git pin requires Ubuntu 24.04' >&2; return 1
	}
	# shellcheck source=/dev/null
	source "${AGENT_HOST_ETC:-/etc/agent-host}/versions.env"
	git_install_package
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then git_install_main; fi
