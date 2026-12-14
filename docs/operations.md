# Operations

Everything here is run from a workstation with AWS credentials and, after the
first apply, a populated `.agent-host.env` (`./bin/agent-host refresh-config`).
Replace `agent-host` with your `name` if you changed it.

## CLI configuration

`AGENT_HOST_CONFIG` selects the local file (default `.agent-host.env`). For the
supported keys in `.agent-host.env.example`, explicit environment wins over the
file, then defaults apply, even when the file is absent. An explicitly empty
variable never takes its value from the file: region/ports/timeouts fall back
to defaults; empty `INSTANCE_ID` fails validation; optional fields stay empty.
The parser preserves literal spaces and `=` in values and never executes shell
code. Unsupported keys such as `PATH`, `HOME` and `BASH_ENV` are ignored.
`agent-host tunnel <port>` overrides `LOCAL_PORTS`.

Timing settings accept only decimal integers with at most nine digits:
`SSM_ONLINE_TIMEOUT` is 0..86400 seconds, `HEALTH_RETRIES` is 0..1000 attempts,
and `HEALTH_INTERVAL` is 0..300 seconds. Leading zeroes are normalized as decimal
(for example `000008` becomes `8`). Zero timeout/retries perform no poll and
make that startup wait fail; zero interval removes its delay. Empty explicit values use the defaults
180/60/5. Invalid syntax or excessive values stop the CLI before any AWS call;
shell or arithmetic expressions are never accepted as timing settings.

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

- the runtime adapter says inactive for `idle_minutes` (30 by default), or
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
  `agent-host-data`, and kept when the instance stops. On NVMe hosts its kernel
  path differs; discovery uses block identity and ancestry, never disk order.
- DLM takes a daily snapshot at 03:00 with 7-day retention, encrypted with the
  same CMK.
- Root is deleted on termination; data is not.
- To restore: stop the instance, create a volume from the snapshot in the same
  AZ, attach it in place of the data volume, start, and run `make provision`.
  `agent-host-mount-data` finds the labeled filesystem and mounts it.

### Data attachment and boot

The mount helper retries only a safely established absence of a candidate.
`AGENT_HOST_DATA_ATTEMPTS=25` and `AGENT_HOST_DATA_INTERVAL=5` mean at most 24
sleeps, 120 seconds plus discovery time. Attempts must be 1..1000 and interval
0..300 whole seconds. Set these on the host when invoking the provisioner if
an attachment needs more time; they are not SSM/Terraform settings. Tests use
`AGENT_HOST_DATA_MOUNTPOINT` and `AGENT_HOST_DATA_FSTAB` for temporary paths;
production defaults remain `/home/agent` and `/etc/fstab`.

Unknown root identity, ambiguous labels/disks, unexpected signatures, partitions,
mounts or probe errors stop provisioning immediately without formatting.
Only a single empty, unmounted non-root disk near the configured size can be
formatted. A labeled ext4 filesystem is reused with its UUID. A stale fstab
target requires manual inspection; the helper will not overwrite it, including
in dry-run. If provisioning was interrupted after mounting, a rerun verifies
the mounted block identity and reconciles missing fstab/state without mounting
or formatting again. Dry-run performs validation and leaves both files intact.

At reboot, systemd requires the fstab mount before starting the runtime. Missing
mounts skip/fail runtime startup; losing `home-agent.mount` also stops it. The
watcher and its shutdown limits remain enabled. No boot unit formats data.

## Recovery

| Symptom | Action |
| --- | --- |
| `up` times out waiting for SSM | Check IAM instance profile and `ssm:describe-instance-information`; try `make ssh` |
| Health fails | `make logs ARGS=runtime`, then `make provision` |
| Watcher never stops | Check `state.json`, the `IdleShutdown` tag, and hold file |
| Secrets missing | Check SSM paths and `journalctl -u agent-host-secrets` |
| Runtime adapter unknown | Check the CLI and `~/.paseo/daemon.log`; restart the unit |

### Recover a failed data mount (human)

1. Inspect cloud-init/provision logs and `journalctl -u home-agent.mount -u
   agent-host-runtime`; check the EBS attachment, label and expected UUID.
   Do not format a volume or guess a device name to recover it.
2. Restore the attachment and correct an obsolete UUID/fstab entry deliberately.
   Run `make provision` from the workstation to rediscover/remount the volume.
3. On the host, if systemd retained a failure, run `sudo systemctl reset-failed
   home-agent.mount agent-host-runtime.service`, then `sudo systemctl start
   home-agent.mount` and `sudo systemctl restart agent-host-runtime.service`.
4. Check `findmnt -rn -o SOURCE,UUID --mountpoint /home/agent`, the expected UUID,
   a known persistent marker, runtime health and `make status` before resuming.

## First-use acceptance (human)

These checks are pending until performed on the real host. Local tests do not
validate AWS/SSM timing, relay, pairing, actual metrics, snapshots or EC2 shutdown.

1. Copy/review non-secret bootstrap variables, initialize bootstrap and review
   its plan; a human or explicitly authorized operator applies it and generates
   `envs/prod/backend.hcl`. Initialize prod with that backend, review its plan
   and apply under that authorization. Never commit
   local tfvars, backend configuration, state or secrets.
2. Once Terraform has created SSM placeholders, replace the runtime password,
   chosen agents' authentication and optional remote-start token outside the
   repository. Run `./bin/agent-host refresh-config`, confirm region/ports and
   that the initial instance is still online in SSM, then `make provision`.
   Verify secret materialization without printing values. If it already stopped,
   a human must start it and wait for SSM before provisioning; `up` health may
   fail until secrets have been materialized.
3. Check `.agent-host.env`, connect over SSM, verify the
   mounted UUID and runtime health. Pair interactively; keep pairing links out
   of logs, issues and PR evidence.
4. Write a marker on EBS, run an agent and observe activity for the pinned
   version. Leave it idle, verify automatic stop, wake it, then confirm the
   marker, configuration and sessions persisted. Keep `[a verificar]` notes
   about empirical adapter details until this evidence exists.
5. Reboot with EBS present and confirm mount precedes runtime. In a controlled
   mount-failure rehearsal, confirm runtime never starts/writes onto root,
   restore attachment/UUID and recover as above. Do not format during this test.

## Change the runtime

1. Edit `agent_host_runtime` (and optionally `agent_host_runtime_version`) in
   `envs/prod/terraform.tfvars`.
2. Review and apply during an explicitly authorized deployment.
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

## Deployment authorization and destructive actions

Planner, coder and reviewer never operate AWS or run mutating Terraform commands.
A general collaborator or the orchestrator may deploy only when the user
explicitly requests it, after verifying the selected AWS profile/account and
reviewing the complete plan. Never apply planned deletions or replacements.

Codex command rules block destructive prefixes such as Terraform destroy,
state rewrites, taint, force-unlock, deleting persistent AWS resources,
force-push and hard reset. These actions require human intervention. Ordinary
AWS commands, apply, import, state reads and push/PR have no extra repository
command restriction; the sandbox, environment approvals and pipeline roles/gates
still apply. Rules are prefix-based and do not cover every flag ordering or AWS
service; inspect the operation rather than relying solely on a rule match.
Restart Codex after changing rules; this does not change higher-level policies.
