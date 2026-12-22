#!/usr/bin/env bash
# Ubuntu archive only. Never downgrade an existing installation silently.
set -euo pipefail

# shellcheck disable=SC1091
# shellcheck source=../../core/lib/debpin.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/../../core/lib" && pwd)/debpin.sh"

# Versions offered for a package with an Ubuntu-only flag per line; the URL
# field must start with the Ubuntu archive.
git_offers() {
	apt-cache madison "$1" | awk -F'|' '
 {gsub(/^[ \t]+|[ \t]+$/, "", $2)
  sub(/^[ \t]+/, "", $3)
  ok = ($3 ~ /^https?:\/\/([a-z0-9.-]+\.)?(archive|security|ports)\.ubuntu\.com\/(ubuntu|ubuntu-ports)([ \t]|\/)/)
  print $2 "\t" ok}'
}

# Highest version satisfying the pin rule that both git and git-man offer
# only from the Ubuntu archive. A version with any foreign line is refused.
git_pin_candidate() {
	local git_offers_list man_offers_list version best=''
	git_offers_list=$(git_offers git) || return 1
	man_offers_list=$(git_offers git-man) || return 1
	while IFS=$'\t' read -r version _; do
		[[ -n "$version" ]] || continue
		debpin_satisfied "$version" "$GIT_PACKAGE_VERSION" || continue
		awk -F'\t' -v v="$version" '$1 == v && $2 != 1 {bad=1} END {exit bad}' <<<"$git_offers_list" || continue
		awk -F'\t' -v v="$version" '$1 == v {found=1; if ($2 != 1) bad=1} END {exit (!found || bad)}' <<<"$man_offers_list" || continue
		if [[ -z "$best" ]] || dpkg --compare-versions "$version" gt "$best"; then best=$version; fi
	done <<<"$git_offers_list"
	[[ -n "$best" ]] || return 1
	printf '%s\n' "$best"
}

git_install_package() {
	local installed target
	case "$(dpkg --print-architecture)" in amd64 | arm64) ;; *) return 1 ;; esac
	[[ "$GIT_PACKAGE_VERSION" =~ ^[0-9a-zA-Z.:+~-]+$ ]] || return 1
	debpin_upstream "$GIT_PACKAGE_VERSION" >/dev/null || return 1
	installed=$(dpkg-query -W -f='${Version}' git 2>/dev/null || true)
	if [[ -n "$installed" ]] && debpin_satisfied "$installed" "$GIT_PACKAGE_VERSION"; then
		[[ "$installed" == "$GIT_PACKAGE_VERSION" ]] ||
			echo "Git $installed satisfies pin $GIT_PACKAGE_VERSION (same upstream, newer Ubuntu revision)" >&2
		return 0
	fi
	if [[ -n "$installed" ]] && dpkg --compare-versions "$installed" gt "$GIT_PACKAGE_VERSION"; then
		echo 'Installed Git is a different upstream than the controlled pin; update the pin, no downgrade' >&2
		return 1
	fi
	# apt verifies signed indexes. Refuse missing pins or a conflicting source
	# offering the same version; both Git and git-man must come from Ubuntu.
	apt-get update || return 1
	target=$(git_pin_candidate) || {
		echo 'Controlled Git pin from Ubuntu unavailable or conflicting origin' >&2
		return 1
	}
	DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
		"git=${target}" "git-man=${target}"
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
