#!/usr/bin/env bash
# Fake health probe.
set -euo pipefail
exit "${FAKE_HEALTH_RC:-0}"
