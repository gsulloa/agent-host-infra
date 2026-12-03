#!/usr/bin/env bash
# Shared helpers for the agent host core.
#
# This file is sourced by root-owned scripts. It deliberately contains no
# runtime names: all runtime-specific behaviour lives under host/runtimes/.
#
# Callers are expected to run with `set -euo pipefail`; tests override the
# AGENT_HOST_* variables below to avoid touching the real machine.

AGENT_HOST_ETC=${AGENT_HOST_ETC:-/etc/agent-host}
AGENT_HOST_STATE_DIR=${AGENT_HOST_STATE_DIR:-/var/lib/agent-host}
AGENT_HOST_RUNTIME_DIR=${AGENT_HOST_RUNTIME_DIR:-/opt/agent-host}
AGENT_HOST_RUN_DIR=${AGENT_HOST_RUN_DIR:-/run/agent-host}
AGENT_HOST_RUN_AS=${AGENT_HOST_RUN_AS:-agent}
AGENT_HOST_DRY_RUN=${AGENT_HOST_DRY_RUN:-0}
AGENT_HOST_METRICS=${AGENT_HOST_METRICS:-on}
AGENT_HOST_IMDS_TAG_DIR=${AGENT_HOST_IMDS_TAG_DIR:-}
AGENT_HOST_LOCK_FILE=${AGENT_HOST_LOCK_FILE:-/run/agent-host/idle.lock}
AGENT_HOST_NOW=${AGENT_HOST_NOW:-}
AGENT_HOST_BOOT_TIME=${AGENT_HOST_BOOT_TIME:-}
AGENT_HOST_SHELL_SESSIONS=${AGENT_HOST_SHELL_SESSIONS:-}

log() {
	local level=$1
	shift
	local message="$*"
	message=${message//\\/\\\\}
	message=${message//\"/\\\"}
	printf '{"ts":"%s","level":"%s","message":"%s"}\n' \
		"$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$level" "$message" >&2
}

die() {
	log error "$*"
	exit 1
}

agent_host_now() {
	if [[ -n "$AGENT_HOST_NOW" ]]; then
		printf '%s\n' "$AGENT_HOST_NOW"
	else
		date +%s
	fi
}

aws_region() {
	printf '%s\n' "${AGENT_HOST_AWS_REGION:-${AWS_REGION:-us-east-1}}"
}

aws_cli() {
	aws --region "$(aws_region)" "$@"
}

ssm_param() {
	local name=$1
	aws_cli ssm get-parameter --name "$name" --with-decryption \
		--query Parameter.Value --output text
}

imds_token() {
	curl -fsS -X PUT 'http://169.254.169.254/latest/api/token' \
		-H 'X-aws-ec2-metadata-token-ttl-seconds: 60'
}

imds() {
	local path=$1 token
	token=$(imds_token 2>/dev/null) || return 1
	curl -fsS -H "X-aws-ec2-metadata-token: ${token}" \
		"http://169.254.169.254${path}"
}

agent_host_instance_id() {
	imds /latest/meta-data/instance-id
}

# Read an instance tag through IMDS. Tests point AGENT_HOST_IMDS_TAG_DIR at a
# directory with one file per tag name, which keeps the idle check hermetic.
imds_tag() {
	local name=$1
	if [[ -n "$AGENT_HOST_IMDS_TAG_DIR" ]]; then
		if [[ -f "${AGENT_HOST_IMDS_TAG_DIR}/${name}" ]]; then
			cat "${AGENT_HOST_IMDS_TAG_DIR}/${name}"
			return 0
		fi
		return 1
	fi
	imds "/latest/meta-data/tags/instance/${name}"
}

run_as_agent() {
	if [[ -z "$AGENT_HOST_RUN_AS" ]]; then
		"$@"
		return
	fi
	runuser -u "$AGENT_HOST_RUN_AS" -- "$@"
}

run_with_timeout() {
	local seconds=$1
	shift
	if command -v timeout >/dev/null 2>&1; then
		timeout "$seconds" "$@"
	else
		"$@"
	fi
}

read_kv() {
	local file=$1
	local key=$2
	awk -F= -v k="$key" '
		$1 == k {
			sub(/^[^=]*=/, "")
			print
			exit
		}
	' "$file"
}

manifest_get() {
	local file=$1
	local key=$2
	awk -F= -v k="$key" '
		$1 == k {
			v = substr($0, length(k) + 2)
			gsub(/^"|"$/, "", v)
			print v
			exit
		}
	' "$file"
}

write_state() {
	local file=$1
	local content=$2
	mkdir -p "$(dirname "$file")"
	local tmp="${file}.tmp.$$"
	printf '%s\n' "$content" >"$tmp"
	mv "$tmp" "$file"
}

shell_sessions_active() {
	if [[ -n "$AGENT_HOST_SHELL_SESSIONS" ]]; then
		[[ "$AGENT_HOST_SHELL_SESSIONS" -gt 0 ]]
		return
	fi
	if command -v loginctl >/dev/null 2>&1; then
		local count
		count=$(loginctl list-sessions --no-legend 2>/dev/null | wc -l | tr -d ' ')
		if [[ "${count:-0}" -gt 0 ]]; then
			return 0
		fi
	fi
	if command -v who >/dev/null 2>&1 && [[ -n "$(who 2>/dev/null)" ]]; then
		return 0
	fi
	return 1
}

# Publish a JSON array of metric objects. The InstanceId dimension and region
# are resolved here so callers only describe the metric itself.
publish_metrics() {
	[[ "$AGENT_HOST_METRICS" == "on" ]] || return 0
	command -v aws >/dev/null 2>&1 || return 0
	command -v jq >/dev/null 2>&1 || return 0

	local instance_id payload
	instance_id=$(agent_host_instance_id 2>/dev/null) || return 0
	payload=$(jq -cn --arg id "$instance_id" --argjson metrics "$1" '
		[$metrics[] | . + {Dimensions: [{Name: "InstanceId", Value: $id}]}]
	') || return 0
	aws_cli cloudwatch put-metric-data --namespace AgentHost \
		--metric-data "$payload" >/dev/null 2>&1 || log warn 'could not publish metrics'
}

# Send the warning once per episode. The marker key must change when a new
# idle episode starts (for example include the boot time in the key).
notify_once() {
	local key=$1
	local message=$2
	local marker="${AGENT_HOST_STATE_DIR}/notified-${key}"
	if [[ -f "$marker" ]]; then
		return 0
	fi
	mkdir -p "$AGENT_HOST_STATE_DIR"
	if [[ -n "${SNS_TOPIC_ARN:-}" ]] && command -v aws >/dev/null 2>&1; then
		aws_cli sns publish --topic-arn "$SNS_TOPIC_ARN" \
			--message "$message" >/dev/null 2>&1 || true
	fi
	if command -v wall >/dev/null 2>&1; then
		printf '%s\n' "$message" | wall 2>/dev/null || true
	fi
	: >"$marker"
}
