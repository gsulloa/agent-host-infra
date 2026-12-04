#!/usr/bin/env bash
# Paseo activity probe for the core idle watcher.
#
# Signals:
#   P1  paseo ls -g --background --json  -> agents with status "running"
#   P2  recent client requests in ~/.paseo/daemon.log (last 120 s)
#
# Always prints valid JSON and exits 0. A missing CLI, missing log or parse
# failure yields status "unknown" and active false; it must never keep the host
# alive because the adapter is broken.
#
# [a verificar] against Paseo 0.15.4: the log metric field shape and the exact
# request-type names are empirical and can change between releases.

set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PASEO_HOME_DIR=${PASEO_HOME:-/home/agent/.paseo}
WINDOW_SECONDS=${PASEO_ACTIVITY_WINDOW:-120}

run_with_timeout() {
	local seconds=$1
	shift
	if command -v timeout >/dev/null 2>&1; then
		timeout "$seconds" "$@"
	else
		"$@"
	fi
}

runtime_name=paseo
if [[ -r "${script_dir}/manifest.env" ]]; then
	name=$(awk -F= '$1 == "RUNTIME_NAME" { print $2; exit }' "${script_dir}/manifest.env")
	[[ -n "$name" ]] && runtime_name=$name
fi

cli_ok=false
running_agents=0
if command -v paseo >/dev/null 2>&1; then
	if output=$(run_with_timeout 8 paseo ls -g --background --json --home "$PASEO_HOME_DIR" 2>/dev/null); then
		if command -v jq >/dev/null 2>&1 && printf '%s' "$output" | jq -e . >/dev/null 2>&1; then
			running_agents=$(printf '%s' "$output" | jq -r '
				(if type == "array" then . else (.data // []) end)
				| [ .[] | select(.status == "running") ] | length
			' 2>/dev/null || printf '0')
			cli_ok=true
		fi
	fi
fi

log_ok=false
client_requests=0
if [[ -x "${script_dir}/lib/client-requests.sh" ]] &&
	[[ -r "${PASEO_HOME_DIR}/daemon.log" ]] &&
	command -v jq >/dev/null 2>&1; then
	if client_requests=$(run_with_timeout 6 "${script_dir}/lib/client-requests.sh" \
		--since "$WINDOW_SECONDS" --log "${PASEO_HOME_DIR}/daemon.log" 2>/dev/null); then
		[[ "$client_requests" =~ ^[0-9]+$ ]] || client_requests=0
		log_ok=true
	fi
fi

active=false
if [[ "$running_agents" -gt 0 || "$client_requests" -gt 0 ]]; then
	active=true
fi

status=unknown
if [[ "$cli_ok" == true || "$log_ok" == true ]]; then
	status=ok
fi

if command -v jq >/dev/null 2>&1; then
	jq -cn \
		--arg runtime "$runtime_name" \
		--arg status "$status" \
		--argjson active "$active" \
		--argjson running "$running_agents" \
		--argjson requests "$client_requests" \
		--argjson cli_ok "$cli_ok" \
		--argjson log_ok "$log_ok" \
		'{
			runtime: $runtime,
			status: $status,
			active: $active,
			signals: {
				running_agents: $running,
				recent_client_requests: $requests,
				cli_ok: $cli_ok,
				log_ok: $log_ok
			},
			reasons: (
				(if $running > 0 then ["running_agents:\($running)"] else [] end) +
				(if $requests > 0 then ["recent_client_requests:\($requests)"] else [] end)
			)
		}'
else
	printf '{"runtime":"%s","status":"%s","active":%s,"signals":{},"reasons":[]}\n' \
		"$runtime_name" "$status" "$active"
fi

exit 0
