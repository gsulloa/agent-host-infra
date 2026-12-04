#!/usr/bin/env bash
# Template upgrade. Keep state; reinstall the new version only.

set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
exec "${script_dir}/install.sh"
