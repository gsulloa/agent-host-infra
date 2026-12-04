#!/usr/bin/env bats
# Repository invariants: layer separation, safety defaults and packaging.

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
}

@test "generic layers do not embed a runtime name" {
	for dir in modules bin host/core host/agents; do
		[[ -d "$dir" ]] || continue
		! grep -ri 'paseo' "$dir"
	done
}

@test "network module has no ingress rules" {
	! grep -rn --exclude-dir=.terraform --exclude-dir=.git 'ingress' modules/network
}

@test "cloud-init stays below the 16 KB user_data limit" {
	size=$(wc -c <host/cloud-init.yaml.tftpl | tr -d ' ')
	[ "$size" -lt 16384 ]
}

@test "sshd hardening disables passwords and root" {
	grep -q '^PasswordAuthentication no$' host/core/sshd/99-agent-host.conf
	grep -q '^KbdInteractiveAuthentication no$' host/core/sshd/99-agent-host.conf
	grep -q '^PermitRootLogin no$' host/core/sshd/99-agent-host.conf
	grep -q '^PubkeyAuthentication yes$' host/core/sshd/99-agent-host.conf
}

@test "idle.conf template exposes the SSM-driven keys" {
	for key in IDLE_LIMIT_MIN BOOT_GRACE_MIN WARN_MIN MAX_UPTIME_HOURS \
		SNS_TOPIC_ARN METRICS_ENABLED; do
		grep -q "^${key}=" host/core/idle.conf.tmpl
	done
}

@test "generated and secret files are not tracked" {
	! git ls-files | grep -E '(^|/)backend\.hcl$'
	! git ls-files | grep -E '(^|/)\.agent-host\.env$'
	! git ls-files | grep -E '(^|/)\.terraform/'
	! git ls-files | grep -E '\.tfstate(\.|$)'
}

@test "all host scripts have a shebang" {
	for script in host/core/provision host/core/bin/* host/agents/*/install.sh \
		host/runtimes/*/*.sh host/runtimes/*/lib/*.sh; do
		[[ -f "$script" ]] || continue
		head -n1 "$script" | grep -q '^#!'
	done
}

@test "host core entrypoints are executable" {
	[ -x host/core/provision ]
	for script in host/core/bin/*; do
		[ -x "$script" ]
	done
}

@test "EC2 safety and encryption defaults are enforced" {
	grep -q 'http_tokens *= *"required"' modules/host/compute.tf
	grep -q 'instance_initiated_shutdown_behavior *= *"stop"' modules/host/compute.tf
	grep -q 'disable_api_termination *= *true' modules/host/compute.tf
	grep -q 'encrypted *= *true' modules/host/compute.tf
	grep -q 'prevent_destroy *= *true' modules/host/compute.tf
	grep -q 'encrypted *= *true' modules/host/storage.tf
	grep -q 'prevent_destroy *= *true' modules/host/storage.tf
}

@test "SSM publishes the data volume size used by the mount helper" {
	grep -q 'data_volume_gb *= *tostring(var.data_volume_gb)' modules/host/ssm.tf
}

@test "terraform plan artifacts are not tracked" {
	! git ls-files | grep -E '\.tfplan$'
}

@test "no AWS access keys are committed" {
	! git grep -qE 'AKIA[0-9A-Z]{16}' -- . ':(exclude)*.md'
}
