# Operations

Everything here is run from a workstation with AWS credentials and, after the
first apply, a populated `.agent-host.env` (`./bin/agent-host refresh-config`).
Replace `agent-host` with your `name` if you changed it.

## Start and stop

```sh
make up            # start, wait for SSM and health, print connection info
make down          # pre-stop the runtime, then stop the instance
make down ARGS=--force  # skip the pre-stop hook
make status        # EC2 state, runtime, health, watcher state, cost
```

`up` is idempotent. SSM `Online` is waited up to 180 s and health up to 60
attempts of 5 s. A stopped instance still bills EBS and snapshots.

## Idle shutdown

The `agent-host-idle.timer` runs the watcher every 60 s. It shuts down when:

- no shell session and the runtime adapter says inactive for `idle_minutes`
  (30 by default), or
- uptime exceeds `max_uptime_hours` (12), even if active.

Exceptions: the first `boot_grace_minutes` (15), an `IdleShutdown=disabled`
pin, or a future hold file. A T-5 warning is sent once per idle episode.

`activity.sh` failure, timeout, missing log or invalid JSON is treated as
inactive; a broken adapter must not pin the host on. Three consecutive unknown
results restart `agent-host-runtime` at most once per hour.

### Hold

```sh
make hold ARGS=2h30m   # 30m, 1h, 2h30m, 90s
```

Writes an epoch to `/var/lib/agent-host/hold-until`. Holds do not override max
uptime.

### Pin

```sh
make pin ARGS=on
make pin ARGS=off
```

Creates/deletes the `IdleShutdown=disabled|enabled` instance tag. Pinning wins
over both idle and max uptime. It needs local `ec2:CreateTags` permission and is
not available through the remote-start Lambda.

## Logs and provisioning

```sh
make logs ARGS=runtime
make logs ARGS=idle
make logs ARGS=provision
make logs ARGS="runtime --follow"
make provision          # re-download the bundle and re-run the provisioner
```

`provision` is idempotent. It reloads SSM config, secrets, agent CLIs, the
runtime and the units without recreating the instance.

## Secrets

Terraform creates SecureString placeholders under `/agent-host/common/*`,
`/agent-host/runtime/<runtime>/*` and `/agent-host/remote-start/token`. Set real
values outside the repo:

```sh
aws ssm put-parameter --overwrite --name /agent-host/common/gh_token \
  --type SecureString --key-id alias/agent-host --value '<pat>'
```

Then restart the materializer and the runtime:

```sh
make provision
```

The watched paths are `/run/agent-host/secrets.env` (common + runtime) and
`/run/agent-host/runtime.env` (runtime only), both `0600 agent:agent` on tmpfs.
`REPLACE_ME` values are skipped. Rotate the GitHub PAT within 90 days.

## Snapshots and data

- The data volume is `/dev/sdf`, mounted at `/home/agent`, labeled
  `agent-host-data`, and kept when the instance stops.
- DLM takes a daily snapshot at 03:00 with 7-day retention, encrypted with the
  same CMK.
- Root is deleted on termination; data is not.
- To restore: stop the instance, create a volume from the snapshot in the same
  AZ, attach it in place of the data volume, start, and run `make provision`.
  `agent-host-mount-data` finds the labeled filesystem and mounts it.

## Recovery

| Symptom | Action |
| --- | --- |
| `up` times out waiting for SSM | Check IAM instance profile and `ssm:describe-instance-information`; try `make ssh` |
| Health fails | `make logs ARGS=runtime`, then `make provision` |
| Watcher never stops | Check `state.json`, the `IdleShutdown` tag, and hold file |
| Secrets missing | Check SSM paths and `journalctl -u agent-host-secrets` |
| Runtime adapter unknown | Check the CLI and `~/.paseo/daemon.log`; restart the unit |

## Change the runtime

1. Edit `agent_host_runtime` (and optionally `agent_host_runtime_version`) in
   `envs/prod/terraform.tfvars`.
2. Review and apply with a human.
3. Run `make provision`. The provisioner runs the previous `uninstall.sh`,
   switches the `runtime` symlink, installs the new runtime and restarts the
   unit. State under `/home/agent` is preserved.
4. Verify `make status` and `state.json`.

Only one runtime is active. Multi-runtime would need a templated unit and
signal aggregation, which is out of scope.

## Connection

- `make ssh`: SSM shell. The CLI also prints the `~/.ssh/config` snippet.
- `make tunnel ARGS=6767`: port-forward the runtime port.
- `make connect`: interactive pairing (QR). `./bin/agent-host connect --info`
  prints commands without the sensitive pairing link.

## Cost

On-demand `m7g.large` ≈ `estimated_hourly_usd` while running; no NAT, EIP or
endpoints. EBS and snapshots bill while stopped. The budget alerts at 80 %
actual and 100 % forecast when `alert_email` is set.

## Human-only actions

`terraform apply`, `destroy`, `state`, `import` and any mutating AWS operation
outside the CLI are human actions. The agent never runs them.
