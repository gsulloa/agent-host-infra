#!/usr/bin/env bash
# Paseo health probe: HTTP health endpoint plus a reachable daemon. <5 s.
#
# Exit 0 only when both checks pass. Diagnostic lines go to stderr and never
# include configuration values.

set -euo pipefail

PASEO_HOME_DIR=${PASEO_HOME:-/home/agent/.paseo}
PORT=${PASEO_PORT:-6767}

run_with_timeout() {
	local seconds=$1
	shift
	if command -v timeout >/dev/null 2>&1; then
		timeout "$seconds" "$@"
	else
		"$@"
	fi
}

if ! run_with_timeout 3 curl -fsS --max-time 3 "http://127.0.0.1:${PORT}/api/health" >/dev/null 2>&1; then
	echo 'health: HTTP endpoint is not healthy' >&2
	exit 1
fi

if ! command -v paseo >/dev/null 2>&1; then
	echo 'health: paseo CLI not found' >&2
	exit 1
fi

if ! status_json=$(run_with_timeout 2 paseo status --json --home "$PASEO_HOME_DIR" 2>/dev/null); then
	echo 'health: paseo status failed' >&2
	exit 1
fi

connected=$(printf '%s' "$status_json" | jq -r '.connectedDaemon // .data.connectedDaemon // empty' 2>/dev/null || true)
if [[ "$connected" != "reachable" ]]; then
	echo "health: daemon is not reachable" >&2
	exit 1
fi

exit 0
