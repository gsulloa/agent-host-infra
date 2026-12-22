#!/usr/bin/env bash
# Stop the daemon cleanly before shutdown. Tolerates an already-stopped daemon
# and never blocks for more than 60 seconds.

set -euo pipefail

PASEO_HOME_DIR=${PASEO_HOME:-/home/agent/.paseo}
AGENT_USER=${AGENT_HOST_RUN_AS:-agent}
AGENT_HOME=/home/${AGENT_USER}

# The idle watcher runs this probe as root. Run the CLI as the runtime user so it
# never leaves root-owned files (cli-client-id) in PASEO_HOME and reaches the
# daemon's owner socket the same way an agent session does.
paseo_cmd=(paseo)
if [[ "$(id -u)" -eq 0 ]] && id -u "$AGENT_USER" >/dev/null 2>&1 &&
	command -v runuser >/dev/null 2>&1; then
	paseo_cmd=(runuser -u "$AGENT_USER" -- env HOME="$AGENT_HOME" PASEO_HOME="$PASEO_HOME_DIR" paseo)
fi

if ! command -v paseo >/dev/null 2>&1; then
	exit 0
fi

if command -v timeout >/dev/null 2>&1; then
	timeout 60 "${paseo_cmd[@]}" daemon stop --home "$PASEO_HOME_DIR" >/dev/null 2>&1 || true
else
	"${paseo_cmd[@]}" daemon stop --home "$PASEO_HOME_DIR" >/dev/null 2>&1 || true
fi

exit 0
