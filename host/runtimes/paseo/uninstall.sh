#!/usr/bin/env bash
# Remove the Paseo CLI and stop the unit. Never delete ~/.paseo.

set -euo pipefail

systemctl disable --now agent-host-runtime.service 2>/dev/null || true
npm uninstall -g @getpaseo/cli >/dev/null 2>&1 || true

echo 'uninstalled paseo; state under /home/agent/.paseo was preserved'
