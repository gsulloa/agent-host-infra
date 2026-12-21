.PHONY: check check-strict fmt test lint runtime-check \
	up down status ssh tunnel connect setup hold pin logs provision plan apply

ARGS ?=

check:
	@bash scripts/check.sh
check-strict:
	@STRICT=1 bash scripts/check.sh
test: check
lint: check
fmt:
	@bash scripts/check.sh --fmt
runtime-check:
	@bats tests/contract
	@for dir in host/runtimes/*/tests; do \
		if [ -d "$$dir" ]; then bats -r "$$dir"; fi; \
	done

# Host lifecycle commands delegate to the local CLI. Pass extra arguments with
# ARGS, e.g. `make hold ARGS=2h`, `make pin ARGS=on`, `make down ARGS=--force`.
up down status ssh tunnel connect hold pin logs provision:
	@./bin/agent-host $@ $(ARGS)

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
