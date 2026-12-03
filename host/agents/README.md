# Agent CLIs

Each subdirectory installs one command-line agent on the host. The provisioner
runs `install.sh` for every name listed in the `agent_clis` Terraform variable
(`["claude-code","codex","gh"]` by default).

## Adding a CLI

1. Create `host/agents/<name>/install.sh`, executable, `set -euo pipefail`.
2. Read the pin from `/etc/agent-host/versions.env` (fall back to an env var)
   and fail clearly when it is missing.
3. Make it idempotent: detect the installed version and skip when it matches.
4. Never print tokens, never write into the agent's `$HOME`, never log in.
5. Add the pin to `host/versions.env` and the name to `agent_clis` in
   `envs/prod/terraform.tfvars`.
6. Run `shellcheck host/agents/<name>/install.sh` and `make check`.

Pins live in `host/versions.env`. Bump them there and publish a new bundle;
the provisioner copies the file to `/etc/agent-host/versions.env` on the next
run, so no instance recreation is needed.
