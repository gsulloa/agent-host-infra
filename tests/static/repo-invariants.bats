#!/usr/bin/env bats
# Repository invariants: layer separation, safety defaults and packaging.
bats_require_minimum_version 1.5.0

setup() {
	REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
	cd "$REPO_ROOT"
}

# Only scan source trees, including untracked sources, and prune generated caches.
generic_layers_clean() {
 local root=$1 dir
 for dir in modules bin host/core host/agents; do
  [[ -d "$root/$dir" ]] || continue
  if grep -ri --exclude-dir=.terraform --exclude-dir=.git --exclude-dir=node_modules 'paseo' "$root/$dir"; then
   return 1
  fi
 done
}

@test "generic layers do not embed a runtime name" {
 generic_layers_clean "$REPO_ROOT"
}

@test "generic scan ignores provider caches but detects real source" {
 local tree
 tree=$(mktemp -d)
 mkdir -p "$tree/modules/example/.terraform/providers/nested"
 printf 'paseo\000provider' > "$tree/modules/example/.terraform/providers/nested/provider"
 run generic_layers_clean "$tree"
 [ "$status" -eq 0 ]
 printf 'paseo\n' > "$tree/modules/example/main.tf"
 run generic_layers_clean "$tree"
 rm -rf "$tree"
 [ "$status" -ne 0 ]
}

@test "required daemon fixtures are tracked and other logs ignored" {
 for name in daemon-log-empty daemon-log-metrics; do
  git ls-files --error-unmatch "host/runtimes/paseo/fixtures/$name.log"
 done
 git check-ignore -q host/runtimes/paseo/fixtures/operational.log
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

@test "provision refreshes the agents pipeline after the runtime restart and never aborts on it" {
	grep -q 'agent-host-pipeline" --provision || rc=\$?' host/core/provision
	local cli_line pipeline_line
	cli_line=$(grep -n '^run systemctl restart agent-host-runtime.service$' host/core/provision | cut -d: -f1)
	pipeline_line=$(grep -n '^refresh_agents_pipeline$' host/core/provision | cut -d: -f1)
	[ -n "$cli_line" ] && [ -n "$pipeline_line" ] && [ "$pipeline_line" -gt "$cli_line" ]
}

@test "the pipeline entrypoint drops to agent with a clean environment" {
	grep -q 'runuser -u agent' host/core/bin/agent-host-pipeline
	grep -q 'env -i' host/core/bin/agent-host-pipeline
}

@test "host code never clones GitHub over SSH" {
	! grep -rn 'git clone git@' host
	# The SSH forms may only appear in pipeline.sh as insteadOf/allowlist data.
	local files
	files=$(grep -rl 'git@github.com:' host || true)
	[ -z "$files" ] || [ "$files" = host/core/lib/pipeline.sh ]
}

@test "openspec is pinned, installed without lifecycle scripts and enabled by default" {
	grep -q '^OPENSPEC_VERSION=1\.6\.0$' host/versions.env
	grep -q -- '--ignore-scripts' host/agents/openspec/install.sh
	[ -x host/agents/openspec/install.sh ]
	grep -q 'default *= *\["claude-code", "codex", "gh", "openspec"\]' modules/host/variables.tf
	grep -q 'default *= *\["claude-code", "codex", "gh", "openspec"\]' envs/prod/variables.tf
}

@test "setup keeps the git pin rule and quiet foreground without touching pipeline signals" {
 root=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
 grep -q 'setup_tool_pinned "\$name" "\$current" "\$wanted"' "$root/host/core/bin/agent-host-setup"
 grep -q 'fg >/dev/null' "$root/host/core/lib/setup.sh"
 grep -q 'timeout -k 5s "${secs}s" "\$@"' "$root/host/core/lib/pipeline.sh"
 grep -q 'trap _pipeline_abort INT TERM HUP' "$root/host/core/lib/pipeline.sh"
}

@test "development guide lists every tool the strict gate requires" {
	section=$(awk '/^## Requirements/ {f=1; next} /^## / {f=0} f' docs/development.md)
	[ -n "$section" ]
	tools=$(grep -oE 'available [a-z0-9]+' scripts/check.sh | awk '{print $2}' | sort -u)
	[[ "$tools" == *node* ]]
	for tool in $tools; do
		if [ "$tool" = terraform ]; then
			[[ "$section" == *Terraform* ]] || {
				echo "missing Terraform"
				return 1
			}
		else
			[[ "$section" == *"\`$tool\`"* ]] || {
				echo "missing $tool"
				return 1
			}
		fi
	done
}

@test "nvm pin is a peeled commit compared with HEAD^{commit}" {
	grep -Eq '^NVM_COMMIT=[a-f0-9]{40}$' host/versions.env
	# v0.42.0 annotated tag object (issue #39); the pin must be its ^{} commit.
	run ! grep -q '^NVM_COMMIT=d849570131111dc1c5bc7aac5f7c1fb4de8fbe86$' host/versions.env
	grep -Fq "rev-parse --verify --quiet 'HEAD^{commit}'" host/core/lib/setup.sh
	grep -Fq 'refs/tags/<version>^{}' host/versions.env
}

@test "README presents the project with Mermaid diagrams, docs and an MIT license" {
	grep -qx '```mermaid' README.md
	grep -qx 'MIT License' LICENSE
	grep -qE '^Copyright \(c\) [0-9]{4} ' LICENSE
	grep -qF '](LICENSE)' README.md
	for doc in docs/deployment.md docs/development.md docs/operations.md; do
		grep -qF "]($doc" README.md || {
			echo "README does not link $doc"
			return 1
		}
	done
}
