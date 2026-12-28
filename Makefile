.PHONY: check check-strict fmt test lint runtime-check gate-tools \
	up down status ssh tunnel connect setup hold pin logs provision handoff plan apply

ARGS ?=

check:
	@bash scripts/check.sh
check-strict:
	@STRICT=1 bash scripts/check.sh
test: check
lint: check
fmt:
	@bash scripts/check.sh --fmt
# Install the pinned gate tools (versions and sha256 in host/versions.env) into
# a user prefix; no sudo. On the host, make provision installs them system-wide.
gate-tools:
	@bash host/core/bin/agent-host-gate-tools install --prefix "$${AGENT_HOST_GATE_PREFIX:-$${XDG_DATA_HOME:-$$HOME/.local/share}/agent-host-gate}"
runtime-check:
	@bats tests/contract
	@for dir in host/runtimes/*/tests; do \
		if [ -d "$$dir" ]; then bats -r "$$dir"; fi; \
	done

# Host lifecycle commands delegate to the local CLI. Pass extra arguments with
# ARGS, e.g. `make hold ARGS=2h`, `make pin ARGS=on`, `make down ARGS=--force`.
up down status ssh tunnel connect hold pin logs provision:
	@./bin/agent-host $@ $(ARGS)

# Push a branch and start an agent on it on the host. Usage:
#   make handoff BRANCH=feat/x BRIEF=/abs/brief.md [REPO=/abs/clone] [PROVIDER=claude/opus] [HOLD=4h|none] [TITLE=...]
# Relative REPO/BRIEF paths resolve from this repository's root.
# Values travel as environment variables, never through the recipe shell.
handoff: export AGENT_HOST_HANDOFF_REPO := $(or $(REPO),$(AGENT_HOST_HANDOFF_REPO))
handoff: export AGENT_HOST_HANDOFF_BRANCH := $(or $(BRANCH),$(AGENT_HOST_HANDOFF_BRANCH))
handoff: export AGENT_HOST_HANDOFF_BRIEF := $(or $(BRIEF),$(AGENT_HOST_HANDOFF_BRIEF))
handoff: export AGENT_HOST_HANDOFF_TITLE := $(or $(TITLE),$(AGENT_HOST_HANDOFF_TITLE))
handoff: export AGENT_HOST_HANDOFF_PROVIDER := $(or $(PROVIDER),$(AGENT_HOST_HANDOFF_PROVIDER))
handoff: export AGENT_HOST_HANDOFF_HOLD := $(or $(HOLD),$(AGENT_HOST_HANDOFF_HOLD))
handoff:
	@./bin/agent-host handoff

# Personal answers are read only inside the remote terminal.
setup:
	@./bin/agent-host setup

plan:
	@terraform -chdir=envs/prod init -backend-config=backend.hcl
	@terraform -chdir=envs/prod plan

# This helper never applies: deployment requires reviewing the actual plan.
apply:
	@printf '%s\n' "WARNING: 'make apply' does not apply infrastructure." >&2
	@printf '%s\n' "Review the plan, then run terraform apply from envs/prod during an authorized deployment." >&2
