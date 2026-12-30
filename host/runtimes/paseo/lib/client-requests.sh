#!/usr/bin/env bash
# Count recent client requests recorded by Paseo's daemon log.
#
# Reads JSON log lines whose msg is ws_runtime_metrics and sums the counts in
# inboundSessionRequestTypesTop, ignoring the noisy keys below. Prints one
# integer; read-only, always exits 0.
#
# Paseo (checked against the 0.15.4 and 0.22.3 sources) logs
# inboundSessionRequestTypesTop as an array of [type, count] pairs, every 30 s.
# An object map is still accepted. Lines without a usable timestamp never
# count, so a malformed log cannot keep the host alive.

set -euo pipefail

since=120
exclude="client_heartbeat,ping,fetch_agents_request,usage.list_reports.request"
log=''
now=${CLIENT_REQUESTS_NOW:-$(date +%s)}

while [[ $# -gt 0 ]]; do
	case "$1" in
	--since)
		since=${2:-120}
		shift 2
		;;
	--exclude)
		exclude=${2:-}
		shift 2
		;;
	--log)
		log=${2:-}
		shift 2
		;;
	--now)
		now=${2:-$now}
		shift 2
		;;
	*)
		shift
		;;
	esac
done

[[ "$since" =~ ^[0-9]+$ ]] || since=120
[[ "$now" =~ ^[0-9]+$ ]] || now=$(date +%s)
[[ -n "$log" ]] || log="${PASEO_HOME:-$HOME/.paseo}/daemon.log"

if [[ ! -r "$log" ]] || ! command -v jq >/dev/null 2>&1; then
	printf '0\n'
	exit 0
fi

tail -n 5000 "$log" 2>/dev/null |
	{ grep -F 'ws_runtime_metrics' || true; } |
	jq -Rrs --argjson since "$since" --argjson now "$now" --arg exclude "$exclude" '
		($exclude | split(",") | map(select(length > 0))) as $ex
		| [
			split("\n")[]
			| fromjson?
			| select(type == "object" and .msg == "ws_runtime_metrics")
			| (.time // .ts // .timestamp) as $t
			| (if ($t | type) == "number" then
					(if $t > 100000000000 then ($t / 1000) else $t end)
				elif ($t | type) == "string" then
					(try ($t | sub("\\.[0-9]+"; "") | fromdateiso8601)
						catch (($t | tonumber?) // 0))
				else 0 end) as $epoch
			| select($epoch > 0 and ($now - ($epoch | floor)) <= $since)
			| (.inboundSessionRequestTypesTop
				// .payload.inboundSessionRequestTypesTop
				// .data.inboundSessionRequestTypesTop
				// []) as $m
			| (if ($m | type) == "array" then
					[ $m[] | select(type == "array" and length >= 2)
						| {key: (.[0] | tostring), value: .[1]} ]
				elif ($m | type) == "object" then
					[ $m | to_entries[] ]
				else [] end)
			| [ .[] | select(.key as $k | ($ex | index($k) | not))
				| (.value | tonumber? // 0) ]
			| add // 0
		]
		| add // 0
	' 2>/dev/null || printf '0\n'
