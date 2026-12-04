#!/usr/bin/env bash
# Install OpenAI Codex globally. Idempotent and safe to re-run on upgrade.

set -euo pipefail

AGENT_HOST_ETC=${AGENT_HOST_ETC:-/etc/agent-host}
VERSION=${CODEX_VERSION:-}

if [[ -z "$VERSION" && -f "${AGENT_HOST_ETC}/versions.env" ]]; then
	# shellcheck disable=SC1091
	source "${AGENT_HOST_ETC}/versions.env"
	VERSION=${CODEX_VERSION:-}
fi
[[ -n "$VERSION" ]] || {
	echo 'CODEX_VERSION is not set' >&2
	exit 1
}

package='@openai/codex'

if command -v npm >/dev/null 2>&1; then
	installed=$(npm ls -g --depth=0 --json "$package" 2>/dev/null |
		jq -r --arg pkg "$package" '.dependencies[$pkg].version // empty' 2>/dev/null || true)
	if [[ "$installed" == "$VERSION" ]]; then
		echo "codex ${VERSION} already installed"
		exit 0
	fi
fi

npm install -g "${package}@${VERSION}"
echo "installed codex ${VERSION}"
