#!/usr/bin/env bash
# Install the GitHub CLI from the official release tarball. No login is run.

set -euo pipefail

AGENT_HOST_ETC=${AGENT_HOST_ETC:-/etc/agent-host}
VERSION=${GH_VERSION:-}

if [[ -z "$VERSION" && -f "${AGENT_HOST_ETC}/versions.env" ]]; then
	# shellcheck disable=SC1091
	source "${AGENT_HOST_ETC}/versions.env"
	VERSION=${GH_VERSION:-}
fi
[[ -n "$VERSION" ]] || {
	echo 'GH_VERSION is not set' >&2
	exit 1
}

if command -v gh >/dev/null 2>&1; then
	installed=$(gh --version 2>/dev/null | awk 'NR==1 {print $3}')
	if [[ "$installed" == "$VERSION" ]]; then
		echo "gh ${VERSION} already installed"
		exit 0
	fi
fi

case "$(uname -m)" in
aarch64 | arm64) arch=arm64 ;;
x86_64 | amd64) arch=amd64 ;;
*) echo "unsupported architecture: $(uname -m)" >&2 && exit 1 ;;
esac

tmp=$(mktemp -d)
# shellcheck disable=SC2064
trap "rm -rf '$tmp'" EXIT

url="https://github.com/cli/cli/releases/download/v${VERSION}/gh_${VERSION}_linux_${arch}.tar.gz"
curl -fsSL "$url" -o "${tmp}/gh.tar.gz"
tar -xzf "${tmp}/gh.tar.gz" -C "$tmp"
install -m 0755 "${tmp}/gh_${VERSION}_linux_${arch}/bin/gh" /usr/local/bin/gh
echo "installed gh ${VERSION}"
