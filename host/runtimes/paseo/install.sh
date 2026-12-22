#!/usr/bin/env bash
# Install Paseo and persist its local configuration. Does not start the unit.
#
# Runs as root from the provisioner. All Paseo commands run as the agent user
# so ~/.paseo stays owned by the runtime user.

set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
AGENT_USER=${AGENT_HOST_RUN_AS:-agent}
AGENT_HOME=/home/${AGENT_USER}
PASEO_HOME_DIR=${AGENT_HOME}/.paseo
WORKTREES_ROOT=${AGENT_HOME}/worktrees
RUNTIME_VERSION=${RUNTIME_VERSION:-0.22.3}

as_agent() {
	if [[ "$(id -u)" -eq 0 ]] && id -u "$AGENT_USER" >/dev/null 2>&1; then
		runuser -u "$AGENT_USER" -- env HOME="$AGENT_HOME" PASEO_HOME="$PASEO_HOME_DIR" "$@"
	else
		env HOME="$AGENT_HOME" PASEO_HOME="$PASEO_HOME_DIR" "$@"
	fi
}

installed=''
if command -v paseo >/dev/null 2>&1; then
	installed=$(paseo --version 2>/dev/null | awk 'NR==1 {print $NF}')
fi
if [[ "$installed" != "$RUNTIME_VERSION" ]]; then
	tmp=$(mktemp -d)
	trap 'rm -rf "$tmp"' EXIT
	# Only a tarball verified against checksums.txt is installed.
	tarball=$("${script_dir}/lib/fetch-package.sh" --version "$RUNTIME_VERSION" --dest "$tmp")
	npm install -g "$tarball"
	installed=$(paseo --version 2>/dev/null | awk 'NR==1 {print $NF}' || true)
	if [[ "$installed" != "$RUNTIME_VERSION" ]]; then
		echo "paseo reports '${installed}', expected ${RUNTIME_VERSION}" >&2
		exit 1
	fi
fi

install -d -o "$AGENT_USER" -g "$AGENT_USER" -m 0750 "$PASEO_HOME_DIR" "$WORKTREES_ROOT"

# Older probes ran the CLI as root and could leave a root-owned client id that
# the agent-side CLI cannot read. Hand it back to the runtime user.
if [[ "$(id -u)" -eq 0 && -f "${PASEO_HOME_DIR}/cli-client-id" ]]; then
	chown -h "${AGENT_USER}:${AGENT_USER}" "${PASEO_HOME_DIR}/cli-client-id"
fi

set_string() {
	as_agent paseo daemon config set "$1" "$2" --home "$PASEO_HOME_DIR" --string >/dev/null
}

set_json() {
	as_agent paseo daemon config set "$1" "$2" --home "$PASEO_HOME_DIR" >/dev/null
}

set_string daemon.listen "127.0.0.1:6767"
set_json daemon.relay.enabled true
set_json daemon.relay.requireProtectedSecurity true
set_json daemon.hostnames '["agent-host"]'
set_string worktrees.root "$WORKTREES_ROOT"

# Paseo (checked up to 0.22.3) reads a new password only from an interactive
# prompt. When a TTY is available we persist the hash; otherwise the runtime
# unit forwards the materialized DAEMON_PASSWORD as PASEO_PASSWORD.
if [[ -n "${DAEMON_PASSWORD:-}" && "$DAEMON_PASSWORD" != REPLACE_ME && -t 0 ]]; then
	as_agent paseo daemon set-password --home "$PASEO_HOME_DIR"
fi

echo "installed paseo ${RUNTIME_VERSION}; state lives in ${PASEO_HOME_DIR}"
