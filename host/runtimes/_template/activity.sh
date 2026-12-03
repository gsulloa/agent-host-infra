#!/usr/bin/env bash
# Template activity probe: always valid JSON, never fails.

set -euo pipefail

printf '%s\n' '{"runtime":"template","status":"unknown","active":false,"signals":{},"reasons":[]}'
