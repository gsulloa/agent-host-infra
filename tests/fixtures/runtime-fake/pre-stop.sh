#!/usr/bin/env bash
# Fake pre-stop hook: append to FAKE_PRE_STOP_LOG when set.

set -euo pipefail

if [[ -n "${FAKE_PRE_STOP_LOG:-}" ]]; then
	printf 'pre-stop\n' >>"$FAKE_PRE_STOP_LOG"
fi
exit 0
