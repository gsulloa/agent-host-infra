# Agent CLIs

Each subdirectory installs one command-line agent on the host. The provisioner
runs `install.sh` for every name listed in the `agent_clis` Terraform variable
(`["claude-code","codex","gh","openspec"]` by default). `openspec` installs
with `npm install -g --ignore-scripts` because the installers run as root.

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

## Interactive setup

`make setup` reuses these installers with a clean system PATH, after explicit
consent for missing/mismatched tools. `git/install.sh` adds the controlled Ubuntu
24.04 archive Git/git-man package pin, supports amd64/arm64 and refuses a silent
downgrade. The pin is a floor within one upstream: the same epoch and upstream
with an equal or newer Ubuntu revision (for example from unattended-upgrades)
is accepted without apt; installs pick the highest such Ubuntu revision offered
for both git and git-man, and another upstream is refused (update the pin in a
reviewed change). It is not added to unattended `agent_clis` by this feature.
Pins for nvm and project Node are separate from system Node in `versions.env`.
Project nvm runs only as agent; global CLI installations continue using system
Node. No installer logs in or modifies personal profiles. The interactive
`core/bin/agent-host-setup-user` owns that work; see the
[setup runbook](../../docs/operations.md#interactive-personal-setup).
