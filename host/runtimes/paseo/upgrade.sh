#!/usr/bin/env bash
# Reinstall the pinned version without touching persistent state.

set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
exec "${script_dir}/install.sh"
