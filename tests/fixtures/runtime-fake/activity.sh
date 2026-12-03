#!/usr/bin/env bash
# Fake runtime activity controlled by the test environment.
#
# FAKE_ACTIVITY_JSON   JSON to print (default: inactive/unknown)
# FAKE_ACTIVITY_SLEEP  seconds to sleep before printing (default: 0)
# FAKE_ACTIVITY_RC     exit code (default: 0)

set -euo pipefail

if [[ -n "${FAKE_ACTIVITY_SLEEP:-}" && "${FAKE_ACTIVITY_SLEEP}" != 0 ]]; then
	sleep "$FAKE_ACTIVITY_SLEEP"
fi

if [[ -n "${FAKE_ACTIVITY_JSON:-}" ]]; then
	printf '%s\n' "$FAKE_ACTIVITY_JSON"
else
	printf '%s\n' '{"runtime":"fake","status":"unknown","active":false,"signals":{},"reasons":[]}'
fi

exit "${FAKE_ACTIVITY_RC:-0}"
