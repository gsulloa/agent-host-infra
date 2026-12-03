#!/usr/bin/env bash
# Stop the daemon cleanly before shutdown. Tolerates an already-stopped daemon
# and never blocks for more than 60 seconds.

set -euo pipefail

PASEO_HOME_DIR=${PASEO_HOME:-/home/agent/.paseo}

if ! command -v paseo >/dev/null 2>&1; then
	exit 0
fi

if command -v timeout >/dev/null 2>&1; then
	timeout 60 paseo daemon stop --home "$PASEO_HOME_DIR" >/dev/null 2>&1 || true
else
	paseo daemon stop --home "$PASEO_HOME_DIR" >/dev/null 2>&1 || true
fi

exit 0
