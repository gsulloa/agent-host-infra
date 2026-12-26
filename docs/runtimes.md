# Runtime contract

A runtime is the agent daemon that runs on the host. The core never embeds a
runtime name; it reads `RUNTIME_NAME` and the scripts under
`/opt/agent-host/runtime/` (a symlink to `host/runtimes/<name>/`).

Only one runtime is active at a time. Switching runtimes is done by changing
`agent_host_runtime` in Terraform and re-running `agent-host provision`; the
data volume is preserved.

## Required files

Every directory under `host/runtimes/` (including `_template`) must contain:

| File | Contract |
| --- | --- |
| `manifest.env` | All keys below; `RUNTIME_NAME` matches the directory (except `_template`, which declares `template`). |
| `install.sh` | Root, idempotent, reads `RUNTIME_VERSION`, never starts the unit. |
| `uninstall.sh` | Root, idempotent, never deletes persistent state. |
| `upgrade.sh` | Root, state-preserving; usually delegates to `install.sh`. |
| `runtime.service` | systemd unit run as `agent` with restart and stop timeout. |
| `health.sh` | Exit 0 healthy, non-zero unhealthy, finishes in <5 s. |
| `activity.sh` | Valid JSON, exit 0 always, <10 s. |
| `pre-stop.sh` | Idempotent, <60 s. |
| `connect.sh` | `--info` prints no credentials; no interactive prompt in that mode. |

## Optional files

| File | Contract |
| --- | --- |
| `handoff.sh` | Lets `make handoff` start work on a branch the core already prepared. Runs as `agent`; the core never names the runtime. |

`handoff.sh --dir <abs path> --branch <b> --title <t> [--provider <p>]` reads the
prompt (at most 24576 bytes) from stdin and prints exactly one JSON line,
`{"workspaceId":"...","agentId":"..."}`. The core guarantees that `<dir>` is a
clone under `/home/agent/worktrees/<owner>/<repo>` whose branch is checked out
nowhere, so the adapter must not create or reset branches. Exit codes: `0` ok,
`2` invalid usage or input, `3` workspace creation failed, `4` the workspace
exists but the agent could not start (stdout then carries only `workspaceId`).
It must not print the prompt, read daemon passwords, or emit pairing links, and
should finish within 200 s. A runtime without the file reports
`handoff-unsupported` and `make handoff` stops before sending any work.

## `manifest.env`

```sh
RUNTIME_NAME=paseo
RUNTIME_DEFAULT_VERSION=0.22.3
RUNTIME_ARCHS="arm64 x86_64"
RUNTIME_NODE_MIN=22.16.0
RUNTIME_REQUIRED_SECRETS="daemon_password"
RUNTIME_LOCAL_PORTS="6767"
RUNTIME_EXTRA_EGRESS=""
RUNTIME_STATE_DIRS="/home/agent/.paseo"
RUNTIME_SUPPORTS_RELAY=true
```

Runtimes may pin package integrity next to the manifest (Paseo:
`checksums.txt`, used by `lib/fetch-package.sh`).

- `RUNTIME_ARCHS` must include `arm64` (the default host).
- `RUNTIME_REQUIRED_SECRETS` becomes SecureString parameters under
  `/agent-host/runtime/<runtime>/`; they are materialized as `UPPER_SNAKE`.
- `RUNTIME_LOCAL_PORTS` is used by the CLI tunnel and by health checks.
- `RUNTIME_EXTRA_EGRESS` is added to the security group egress; keep it empty
  unless the runtime needs an extra destination.
- `RUNTIME_STATE_DIRS` documents paths that must survive upgrades.

## `activity.sh` output

```json
{
  "runtime": "paseo",
  "status": "ok",
  "active": true,
  "signals": {"running_agents": 1, "recent_client_requests": 2},
  "reasons": ["running_agents:1"]
}
```

- `status` is `ok` when at least one signal was read, `unknown` otherwise.
- `active` is a boolean. Broken dependencies must produce
  `status=unknown`, `active=false`, exit 0: a broken adapter must never keep the
  host alive.
- The core also applies a 15 s timeout; run your own internal timeouts below it.

## `runtime.service`

- `User=agent`, `EnvironmentFile=-/run/agent-host/secrets.env` and
  `EnvironmentFile=-/run/agent-host/runtime.env`.
- `RequiresMountsFor=/home/agent` orders and requires the persistent mount
  from fstab, and `ConditionPathIsMountPoint=/home/agent` prevents writing on
  root when that fstab entry is missing. `BindsTo=home-agent.mount` with
  `After=home-agent.mount` stops the runtime if the mount disappears. Keep the
  existing network and secrets dependencies. This applies to `_template` too.
- `Restart=on-failure`, `KillSignal=SIGTERM`, `TimeoutStopSec=60`.
- A runtime that serves local IPC under `$XDG_RUNTIME_DIR` must set
  `RuntimeDirectory` (0700) and `XDG_RUNTIME_DIR` instead of relaxing
  `PrivateTmp`.
- Bind to `127.0.0.1`; the host has no ingress. Remote access is relay or SSM.
- Do not store secrets in the unit; they come from `/run` (tmpfs).
- Do not depend on or order against `agent-host-data-grow.service`: the core grows the data filesystem at boot without blocking the runtime.

## Eligibility

A runtime is eligible only if it:

1. Runs as an unprivileged user and keeps state under `/home/agent`.
2. Can bind to loopback only and reach the internet over 443.
3. Survives SIGTERM within 60 s and does not require a NAT/EIP/ingress.
4. Exposes a local health signal and a way to report activity, even if coarse.
5. Does not need `ec2:*`, IAM changes, or write access to S3/SSM.
6. Declares every required secret in the manifest so the operator creates it (it
   appears in `secret_parameter_names`) and the core can materialize it.

## Adding a runtime

1. `cp -r host/runtimes/_template host/runtimes/<name>` and fill the manifest.
2. Implement the scripts above. Keep `shellcheck` clean.
3. Add at least one fixture and one test.
4. Run `bats tests/contract/runtime-contract.bats` and the runtime's own tests.
5. Set `agent_host_runtime = "<name>"` and apply with a human.
6. After provisioning, check `state.json`, metrics and `agent-host status`.

See `host/runtimes/paseo/` for a complete adapter and `docs/operations.md` for
the runbook.
