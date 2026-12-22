#!/usr/bin/env bash
# Print connection guidance (--info) or start Paseo relay pairing.
#
# --info must never print a pairing link, QR payload or any credential. The
# interactive mode prints the QR directly to the terminal; treat it as
# sensitive and share it only through a trusted channel.

set -euo pipefail

PASEO_HOME_DIR=${PASEO_HOME:-/home/agent/.paseo}

if [[ ${1:-} == "--info" ]]; then
	cat <<'EOF'
Paseo host: ssh://agent-host
Client:     paseo --host ssh://agent-host status
SSM tunnel: aws ssm start-session --target <instance-id> \
              --document-name AWS-StartPortForwardingSession \
              --parameters '{"portNumber":["6767"],"localPortNumber":["6767"]}'
            The tunnelled endpoint requires daemon authentication (Paseo 0.22+).
Pairing:    run without --info to print the relay pairing QR.
The pairing link and QR are sensitive. Share them only through a trusted channel.
EOF
	exit 0
fi

if ! command -v paseo >/dev/null 2>&1; then
	echo 'paseo is not installed' >&2
	exit 1
fi

exec paseo daemon pair --relay --home "$PASEO_HOME_DIR"
