#!/usr/bin/env bash
# Install Claude Code globally. Idempotent and safe to re-run on upgrade.

set -euo pipefail

AGENT_HOST_ETC=${AGENT_HOST_ETC:-/etc/agent-host}
VERSION=${CLAUDE_CODE_VERSION:-}

if [[ -z "$VERSION" && -f "${AGENT_HOST_ETC}/versions.env" ]]; then
	# shellcheck disable=SC1091
	source "${AGENT_HOST_ETC}/versions.env"
	VERSION=${CLAUDE_CODE_VERSION:-}
fi
[[ -n "$VERSION" ]] || {
	echo 'CLAUDE_CODE_VERSION is not set' >&2
	exit 1
}

package='@anthropic-ai/claude-code'

if command -v npm >/dev/null 2>&1; then
	installed=$(npm ls -g --depth=0 --json "$package" 2>/dev/null |
		jq -r --arg pkg "$package" '.dependencies[$pkg].version // empty' 2>/dev/null || true)
	if [[ "$installed" == "$VERSION" ]]; then
		echo "claude-code ${VERSION} already installed"
		exit 0
	fi
fi

npm install -g "${package}@${VERSION}"
echo "installed claude-code ${VERSION}"
