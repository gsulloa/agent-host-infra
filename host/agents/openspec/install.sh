#!/usr/bin/env bash
# Install the OpenSpec CLI globally. Idempotent and safe to re-run on upgrade.
# Lifecycle scripts are skipped: this runs as root and the package's only
# postinstall prints a shell-completion tip.

set -euo pipefail

AGENT_HOST_ETC=${AGENT_HOST_ETC:-/etc/agent-host}
VERSION=${OPENSPEC_VERSION:-}

if [[ -z "$VERSION" && -f "${AGENT_HOST_ETC}/versions.env" ]]; then
	# shellcheck disable=SC1091
	source "${AGENT_HOST_ETC}/versions.env"
	VERSION=${OPENSPEC_VERSION:-}
fi
[[ -n "$VERSION" ]] || {
	echo 'OPENSPEC_VERSION is not set' >&2
	exit 1
}
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
	echo 'OPENSPEC_VERSION must be an exact x.y.z version' >&2
	exit 1
}

package='@fission-ai/openspec'

if command -v npm >/dev/null 2>&1; then
	installed=$(npm ls -g --depth=0 --json "$package" 2>/dev/null |
		jq -r --arg pkg "$package" '.dependencies[$pkg].version // empty' 2>/dev/null || true)
	if [[ "$installed" == "$VERSION" ]]; then
		echo "openspec ${VERSION} already installed"
		exit 0
	fi
fi

npm install -g --ignore-scripts "${package}@${VERSION}"

actual=$(openspec --version 2>/dev/null | awk 'NR==1 {print $1}' || true)
[[ "$actual" == "$VERSION" ]] || {
	echo "openspec reports '${actual}', expected ${VERSION}" >&2
	exit 1
}
echo "installed openspec ${VERSION}"
