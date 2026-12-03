#!/usr/bin/env bash
# Template connect helper. --info must never print secrets.

set -euo pipefail

if [[ ${1:-} == "--info" ]]; then
	echo "template runtime has no remote client; see docs/runtimes.md"
	exit 0
fi

echo "This is the runtime template. Copy the directory and implement connect.sh."
