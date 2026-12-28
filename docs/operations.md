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
`RESTORE_TIMEOUT` (0..86400 seconds, default 2700) and `RESTORE_POLL_INTERVAL`
(0..300 seconds, default 10) follow the same rules and only matter with volume
parking (see Start and stop).

## Start and stop

```sh
make up            # start, wait for SSM and health, print connection info
make down          # pre-stop the runtime, then stop the instance
make down ARGS=--force  # skip the pre-stop hook
make status        # EC2 state, runtime, health, watcher state, cost
```

`up` is idempotent. SSM `Online` is waited up to 180 s and health up to 60
attempts of 5 s. With live volumes a stopped instance still bills EBS and snapshots;
with volume parking it bills only snapshots (see [Volume parking](#volume-parking-58)).

With volume parking (#58) deployed, `up` (and `setup` and `handoff`, which start
the host the same way) does not call `StartInstances`. On every start the CLI reads
`/agent-host/config/volume_parking` and
`/agent-host/config/parking_state_machine_arn` from SSM. If the first parameter
exists, whatever its value (a value other than `enabled` only pauses park and
reconcile, #60), the CLI starts a `restore-cli-*` execution of the parking state
machine, or follows a `restore-*` execution already running, prints the `DataState`
phases (`restore:creating`, `restore:attaching`, ...) as they change, and then
waits for SSM and health as usual. If the mode cannot be read or the ARN is
invalid, nothing is started. The wait is bounded by `RESTORE_TIMEOUT` (2700 s covers
the worst case of #60); on expiry the execution keeps running in AWS and a new
`make up` follows it. A failed restore reports its phase and code, leaves the
volumes in place and sends an SNS alert. `make status` prints a `data:` line with
the current phase when the tag is present. A host started from the console skips the
state machine and has no data volume: see Recovery.

Operator permissions with parking: `ssm:GetParameters` on both parameters,
`states:StartExecution` and `states:ListExecutions` on the state machine,
`states:DescribeExecution` on its executions and `ec2:DescribeInstances`.

### Ready email (volume parking)

With volume parking the unit `agent-host-ready-notify.service` (enabled by
`make provision`, not blocking boot) checks the `DataState` tag on every boot. Only
for a tag of a restore cycle (`phase` `restore:starting` or `started`, cycle
`r-...`) newer than this boot it waits up to `READY_NOTIFY_TIMEOUT` seconds (900 by
default, read from `idle.conf`) for the runtime health probe and publishes once to
the alerts topic through the helper the idle watcher already uses: *Agent host
listo* when healthy, or a not-ready notice on timeout. It publishes nothing without
the tag (parking off, legacy starts) and nothing after a plain reboot. To disable
it: `sudo systemctl disable --now agent-host-ready-notify.service` on the host.

## Idle shutdown

The `agent-host-idle.timer` runs the watcher every 60 s. It shuts down when:

- the runtime adapter says inactive for `idle_minutes` (30 by default), or
- uptime exceeds `max_uptime_hours` (12), even if active.

Exceptions: the first `boot_grace_minutes` (15), an `IdleShutdown=disabled`
pin, or a future hold file. A T-5 warning is sent once per idle episode.

Idle time is counted from the last activity **of this boot**, never from before
it: `state.json` survives stop/start on the root volume, so the watcher clamps
`last_activity` to the boot time and discards the counters of a previous boot
(`state.json` stores the kernel `boot_id`). A host started and left unused shuts
down `idle_minutes` (30) after boot, with the T-5 warning at 25.

What counts as activity (refreshes the idle counter on every tick): a running
agent (adapter `active:true`), the `make setup` lease, a live hold and the pin.
When any of them ends there are a full `idle_minutes` left, with the T-5 warning.

What does **not** count: SSM sessions (`make connect`, `make ssh`, the terminal
left open after the `make setup` wizard finishes), SSH, open port-forwards
without agent traffic, and polling from the control app. For long interactive
work use `make hold ARGS=2h`.

If the watcher cannot publish metrics (missing `aws`/`jq`, no IMDS), it logs a
`metrics skipped: ...` warning (see `make logs ARGS=idle`); the heartbeat alarm
could then stop the host.

`activity.sh` failure, timeout, missing log or invalid JSON is treated as
inactive; a broken adapter must not pin the host on. Three consecutive unknown
results restart `agent-host-runtime` at most once per hour.

### Hold

```sh
make hold ARGS=2h30m   # 30m, 1h, 2h30m, 90s
```

Writes an epoch to `/var/lib/agent-host/hold-until`. Holds do not override max
uptime. While a hold is live it also refreshes the idle counter, so when it
expires or is cleared `idle_minutes` more remain, with the T-5 warning. A hold
does not survive a stop: the watcher discards a hold file written before the
current boot. The host must be running with SSM Online (see "Logs and provisioning").

### Pin

```sh
make pin ARGS=on
make pin ARGS=off
```

Creates/deletes the `IdleShutdown=disabled|enabled` instance tag. Pinning wins
over both idle and max uptime. While pinned the idle counter is refreshed, so
removing the pin leaves `idle_minutes` more (unless max uptime is already
exceeded). It needs local `ec2:CreateTags` permission and is
not available through the remote-start Lambda; the phone control app
(`docs/control-app.md`) can pin and hold.

## Logs and provisioning

```sh
make logs ARGS=runtime
make logs ARGS=idle
make logs ARGS=provision
make logs ARGS="runtime --follow"
make provision          # re-download the bundle and re-run the provisioner
```

`provision` is idempotent. It reloads SSM config, secrets, agent CLIs, the
runtime and the units without recreating the instance. It also refreshes the
agents pipeline as the `agent` user; the result (`agents pipeline ready`,
`pending` or `refresh failed`) is a single line in the `make provision` output
and in `make logs ARGS=provision`, and never aborts provisioning.

`provision` also installs `make` and `ripgrep` with apt and, after restarting
the runtime, the pinned local gate tools (versions and sha256 in
`host/versions.env`) in `/opt/agent-host-gate`, owned by root and outside
`/opt/agent-host` (the bundle sync deletes there). The first run downloads a
few hundred MB; later runs skip tools whose stamp matches. A failure is logged
as a warning and never aborts provisioning. The gate prefers these tools over
any others in `PATH`.

`provision`, `logs`, `hold`, `connect`, `ssh` and `tunnel` require the instance
to be `running` with SSM `Online`. They never start it (that would incur compute
cost): if it is not ready, the CLI stops with `run 'make up' first`. If the idle
watcher stops the host midway, `send-command` is reported as
`InvalidInstanceId` with the same hint. Run `make hold ARGS=1h` before long
provisioning runs.

## Secrets

Terraform does not create or manage secret SecureStrings (a refresh would store
their decrypted values in the state, #18). Create them with the helpers:
`/agent-host/common/*`, `/agent-host/runtime/<runtime>/*` and
`/agent-host/remote-start/token` with `put_agent_secret` below;
`/agent-host/control/*` (when `enable_control_app`) with `put_control_secret` in
`docs/control-app.md`. `terraform output -json secret_parameter_names` lists the
expected names. A missing parameter behaves like `REPLACE_ME`.
The `put_agent_secret` helper below sets every non-control secret. The value is
written to a private temporary file (`umask 077`, `mktemp`), the CLI reads it
with `--cli-input-json file://`, and `rm -f` deletes it as soon as the CLI
returns (also if you interrupt it), with `AWS_PAGER=""` and printing only the
version number. The value never reaches argv, shell history or the terminal
(the prompt reads it without echo). It works in zsh (macOS) and bash (Linux),
also with `noclobber`. Do not use `set -x`.

Typed or pasted values may only contain letters, digits and `._+/=-`, 8 to 4096
characters (GitHub, Anthropic, OpenAI and Claude tokens qualify), so the JSON
needs no escaping. For any other password use `--generate`.

```sh
put_agent_secret() (
  umask 077
  name=$1
  case $name in
  /agent-host/common/gh_token | /agent-host/common/claude_code_oauth_token) ;;
  /agent-host/common/anthropic_api_key | /agent-host/common/openai_api_key) ;;
  /agent-host/remote-start/token) ;;
  /agent-host/runtime/*/*)
    [[ "$name" =~ ^/agent-host/runtime/[a-z0-9-]+/[a-z0-9_]+$ ]] || { echo 'unknown parameter' >&2; exit 2; }
    ;;
  *) echo 'unknown parameter' >&2; exit 2 ;;
  esac
  case ${2-} in
  --generate)
    value=$(openssl rand -hex 32) || exit 1
    [[ "$value" =~ ^[0-9a-f]{64}$ ]] || { echo 'openssl failed' >&2; exit 1; }
    ;;
  --placeholder) value=REPLACE_ME ;;
  '')
    printf 'Value for %s (input hidden): ' "$name" >&2
    IFS= read -rs value || { printf '\n' >&2; echo 'no value read' >&2; exit 1; }
    printf '\n' >&2
    [[ "$value" =~ ^[A-Za-z0-9._+/=-]+$ ]] || { echo 'empty value or unsupported characters' >&2; exit 1; }
    [ "${#value}" -ge 8 ] && [ "${#value}" -le 4096 ] || { echo 'value length must be 8 to 4096' >&2; exit 1; }
    [ "$value" != REPLACE_ME ] || { echo 'use --placeholder' >&2; exit 1; }
    ;;
  *) echo 'usage: put_agent_secret NAME [--generate | --placeholder]' >&2; exit 2 ;;
  esac
  tmp=$(mktemp) || exit 1
  trap 'rm -f -- "$tmp"' EXIT
  trap 'exit 130' INT TERM HUP
  printf '{"Name":"%s","Type":"SecureString","KeyId":"alias/agent-host","Overwrite":true,"Value":"%s"}' \
    "$name" "$value" >|"$tmp"
  rc=0
  AWS_PAGER="" aws ssm put-parameter --cli-input-json "file://$tmp" --query Version --output text || rc=$?
  rm -f -- "$tmp"
  exit "$rc"
)
```

Use it like this:

```sh
put_agent_secret /agent-host/common/gh_token
put_agent_secret /agent-host/remote-start/token --generate
unset -f put_agent_secret
```

The first command asks for the PAT without echo; paste it and press Enter.
Runtime secrets use `/agent-host/runtime/<runtime>/<secret>`; for a password
nobody types (e.g. the runtime daemon password) prefer `--generate`.
`--placeholder` puts `REPLACE_ME` back (revocation). Verify without revealing:

```sh
AWS_PAGER="" aws ssm get-parameter --with-decryption --name /agent-host/common/gh_token \
  --query "[Parameter.Name, Parameter.Version, length(Parameter.Value), Parameter.Value == 'REPLACE_ME']" \
  --output text
```

The helpers always use `alias/agent-host`. Terraform does not manage these
parameters, so it will not detect one re-encrypted with another key; the
pre-apply checklist verifies it.

Then restart the materializer and the runtime:

```sh
make provision
```

The watched paths are `/run/agent-host/secrets.env` (common + runtime) and
`/run/agent-host/runtime.env` (runtime only), both `0600 agent:agent` on tmpfs.
`REPLACE_ME` values are skipped. Rotate the GitHub PAT within 90 days.

### Secrets and the Terraform state

Read-only check (prints no values; needs an authorized deployment and a
verified profile). Expected result: `0`.

```sh
terraform -chdir=envs/prod state pull |
  jq '[.resources[] | select(.mode == "managed" and .type == "aws_ssm_parameter") | .instances[] | select(.attributes.type == "SecureString")] | length'
```

Previous versions of the state object in S3 (the bucket is versioned) can still
hold secrets from before the migration. Bootstrap expires noncurrent state
versions after `state_noncurrent_version_days` days (default 30, see
[bootstrap/README.md](../bootstrap/README.md#recursos-y-costo)); to delete them
right away, see
[Migrate secrets out of the Terraform state](#migrate-secrets-out-of-the-terraform-state-18-human).

## Snapshots and data

Live volumes (default, `enable_volume_parking = false`; the Terraform-managed
volume is `data_live`; deployments with the flag off, prod runs volume parking
since #64):

- The data volume is `/dev/sdg` (hosts deployed before #53 had it at `/dev/sdf`
  until the [migration](#shrink-the-data-volume-53-human) is done), mounted at `/home/agent`, labeled
  `agent-host-data`, and kept when the instance stops. On NVMe hosts its kernel
  path differs; discovery uses block identity and ancestry, never disk order.
- DLM takes a daily snapshot at 03:00 with 7-day retention, encrypted with the
  same CMK. It targets volumes by the `Snapshot=daily` tag. Snapshots of a
  deleted volume are not rotated anymore: delete them manually.
- Root is deleted on termination; data is not.
- To restore: stop the instance, create a volume from the snapshot in the same
  AZ, attach it in place of the data volume (`/dev/sdg`), start, and run `make provision`.
  `agent-host-mount-data` finds the labeled filesystem and mounts it.

Volume parking (`enable_volume_parking = true`):

- With the host stopped there are no volumes: the data lives in verified snapshots.
  The park and restore cycle and the snapshot retention replace DLM, which is
  `DISABLED` (it keeps what it already took and rotates nothing).
- How the cycle works, how to read a failure and how to recover by hand:
  [Volume parking](#volume-parking-58), its
  [error codes](#volume-parking-error-codes),
  [Snapshot retention](#snapshot-retention) and
  [Recover manually from a snapshot](#recover-manually-from-a-snapshot-human).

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

`nofail` on the data fstab entry is deliberate: without it a boot without the
data disk lands in emergency mode, the SSM agent never starts, nobody can fix it
remotely and the watcher does not run, so the instance would stay on and bill.
With `nofail` systemd waits for the device (90 s by default), marks
`home-agent.mount` failed and carries on. The runtime does not start on the root
disk (`RequiresMountsFor`, `ConditionPathIsMountPoint`, `BindsTo`), nothing writes
into `/home/agent` on the root, and the watcher powers the host off after
`boot_grace + idle_minutes`.

With volume parking (#58) a restored data volume can be larger than the ext4 on
it (a snapshot of 30 GiB restored onto 100 GiB). `agent-host-mount-data` grows the
mounted ext4 online with `resize2fs` when the disk is at least 512 MiB larger
than the filesystem, keeps its label and UUID, and refuses to continue if the
filesystem is larger than its disk, the superblock is unreadable, the resize
fails, or label/UUID changed afterwards. It never shrinks and never formats a disk
with a signature. `make provision` grows as part of the normal run, and
`agent-host-data-grow.service` runs `agent-host-mount-data --grow-only` on every
boot once `/home/agent` is mounted (it is skipped without the mount). `--grow-only`
never mounts, formats or writes fstab/state. The unit does not order or block the
runtime: a slow resize (lazy loading of a restored volume) does not delay
`make up`, and a failed resize leaves a valid filesystem at its previous size.
Run `make provision` once after applying #61 and before the first parking cycle so
the unit is installed.

Root disk: the cloud-config does not define `growpart` or `resize_rootfs`, so the
Ubuntu defaults apply (cloud-init runs both on every boot) and a larger restored
root is extended automatically; a test keeps it that way. This cannot be proven
offline. After the first real restore, check on the host `lsblk`, `df -h /` and
`grep -E 'growpart|resize' /var/log/cloud-init.log`.

## Recovery

| Symptom | Action |
| --- | --- |
| `up` times out waiting for SSM | Check IAM instance profile and `ssm:describe-instance-information`; try `make ssh` |
| Health fails | `make up` if the host is stopped, then `make logs ARGS=runtime` and `make provision` |
| `run 'make up' first` or `InvalidInstanceId` | The host is stopped or not yet in SSM: `make up`, then retry |
| Watcher never stops | Check `state.json`, the `IdleShutdown` tag, and hold file |
| Secrets missing | Check SSM paths and `journalctl -u agent-host-secrets` |
| The runtime is down, the host is running and `/home/agent` is not mounted | With volume parking the host was started outside the restore state machine (console). Stop it with `make down`; once the data state is `parked`, run `make up` |
| Runtime adapter unknown | Check the CLI, `~/.paseo/daemon.log` and the owner socket under `/run/agent-host-runtime/paseo/`; restart the unit |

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

## Volume parking (#58)

Volume parking replaces the permanent data volume with snapshots: when the host
stops, the root and data volumes are snapshotted, verified and deleted, and every
start recreates them from the latest verified snapshots. It exists only with
`enable_volume_parking = true` (on in prod since #64; activation runbook:
[volume-parking-activation.md](volume-parking-activation.md));
this runbook is the reference for operating it. Costs and the cycle diagram are
in the [README](../README.md#volume-parking-cycle). The phone app side is in
[control-app.md](control-app.md#volume-parking-62).

### How the cycle works

A **park** starts when EC2 reports `stopped`: both volumes are detached, snapshotted
and, after the guard Lambda re-verifies everything, deleted. A **restore** starts
with every `make up`, web app start, Shortcut or scheduled start: it creates the
volumes from the newest verified snapshots, attaches them and starts the instance.
A daily **reconcile** repairs a half-done cycle, parks live volumes left by a
failed park and, last of all, applies the [snapshot retention](#snapshot-retention).
See the diagram in the [README](../README.md#volume-parking-cycle).

Where things live (`<name>` is the project name, `agent-host` by default):

- Step Function `<name>-parking`, Lambdas `<name>-parking-ops`, `<name>-parking-guard`
  and `<name>-parking-retention`, DynamoDB table `<name>-parking` (lock, state,
  cycles and duration history).
- EventBridge rules `<name>-parking-stopped` and `<name>-parking-reconcile`, and the
  Recycle Bin retention rule for deleted cycle snapshots (7 days).
- SSM parameters `/agent-host/config/volume_parking` (the pause switch) and
  `/agent-host/config/parking_state_machine_arn`.

Common commands (`<state-machine-arn>` comes from
`terraform -chdir=envs/prod output -raw volume_parking_state_machine_arn`):

```sh
terraform -chdir=envs/prod output -raw volume_parking_state_machine_arn
aws stepfunctions list-executions --state-machine-arn <state-machine-arn> --status-filter RUNNING
aws stepfunctions list-executions --state-machine-arn <state-machine-arn> --status-filter FAILED --max-results 10
aws dynamodb get-item --table-name agent-host-parking --consistent-read --key '{"pk":{"S":"lock"},"sk":{"S":"lock"}}'
```

A manual reconcile (the usual recovery action) and a manual restore:

```sh
aws stepfunctions start-execution --state-machine-arn <state-machine-arn> --name reconcile-manual-<yyyymmddThhmmssZ> --input '{"action":"reconcile","trigger":"manual"}'
aws stepfunctions start-execution --state-machine-arn <state-machine-arn> --name restore-manual-<yyyymmddThhmmssZ> --input '{"action":"restore","requested_by":"manual"}'
```

`make up` is the normal restore retry. An empty lock item means nothing is running.

### Phases

The state is the instance tag `DataState`, `v=1 phase=<phase> progress=<0-100> ...`.
`make status` prints it in the `data:` line; otherwise read it with:

```sh
aws ec2 describe-tags --filters Name=resource-id,Values=<instance-id> Name=key,Values=DataState
```

| DataState phase | Cycle | What happens | Typical duration |
| --- | --- | --- | --- |
| `restore:waiting` | restore | The restore waits for the lock (a park or reconcile is running) or for the instance to finish stopping | seconds, up to minutes |
| `restore:creating` | restore | Volumes are created from the newest verified snapshots (or live ones are reused) | seconds to a few minutes |
| `restore:attaching` | restore | Volumes are attached at `/dev/sda1` and `/dev/sdg` | seconds |
| `restore:starting` | restore | The instance is started and waited until `running` | 1 to 3 minutes |
| `park:detaching` | park | Root, then data, are detached from the stopped instance | seconds |
| `park:snapshotting` | park | One snapshot per volume; `progress` follows the snapshots | minutes (the first one is full) |
| `park:verifying` | park | The guard checks every condition and deletes the volumes; a restore can no longer preempt | under a minute |
| `seed:snapshotting` | seed | Same snapshots, volumes stay attached (activation only) | minutes |
| `seed:verifying` | seed | The guard verifies and tags the snapshots without deleting | under a minute |
| `reconcile:inspecting` | reconcile | The daily check, a manual one, or the retention step at its end | seconds |
| `parked` | park | Volumes deleted, verified snapshots hold the data | terminal |
| `seeded` | seed | Snapshots verified, volumes kept | terminal |
| `started` | restore | Volumes attached and instance started | terminal |
| `attached` | restore, reconcile | Volumes attached, instance not started | terminal |
| `aborted` | park | A restore preempted the park and reattached the same volumes | terminal |
| `failed` | any | The cycle stopped; the tag also carries `at=<phase>` and `err=<code>` | terminal, see the error codes |

The snapshot retention runs inside `reconcile:inspecting` and never changes the tag.
No tag means volume parking never ran (live volumes, or before the seed).

### Volume parking error codes

A failed cycle ends `FAILED`, writes `phase=failed ... err=<code>` to `DataState`
and sends one SNS alert. Every park failure leaves the volumes in place. The
snapshot retention is separate: its failures only alert (see below).

| Code | Volumes and data | What to do |
| --- | --- | --- |
| `invalid_input` | Nothing changed | Integration bug in the caller (CLI, app, schedule): check its version and logs |
| `disabled` | Nothing changed (a skip, not a failure) | The `volume_parking` parameter is not `enabled`; the next apply restores it, see the [kill switch](#kill-switch-pause-parking-and-go-back-to-live-volumes-human) |
| `lock_timeout` | Nothing changed by this execution | Another cycle held the lock for 20 minutes: list the RUNNING executions, wait or retry |
| `lock_lost` | Stopped before deleting anything | Another execution took the lock: look for duplicates and run a manual reconcile |
| `instance_not_stopped` | Nothing changed | Wait until the instance is `stopped` and retry |
| `instance_started` | Volumes intact (maybe detached) | `make down`, wait for `stopped`, run a manual reconcile |
| `unexpected_volumes` | Nothing changed | An extra device (for example the old `/dev/sdf`) is attached: inspect it, detach only after confirming it holds no data, never delete it |
| `missing_tags` | Nothing changed | Tag the volumes as in the seed procedure, then run a reconcile |
| `wrong_kms` | Nothing changed | A volume is not encrypted with the project key: it needs a human migration (open an issue) |
| `detach_timeout` | Volumes intact | Check `describe-volumes` and run a manual reconcile; never force-detach a volume of a running instance |
| `snapshot_error` | Volumes intact | Run a manual reconcile (it takes new snapshots); a human may delete the failed snapshot |
| `snapshot_timeout` | Volumes intact | The snapshot may still complete; the next reconcile takes and verifies new ones |
| `guard_rejected` | Volumes intact | Read the reasons in the SNS alert, fix the cause and run a reconcile |
| `delete_failed` | Snapshot verified, volume still alive (it bills) | Run a manual reconcile |
| `no_source_snapshot` | Nothing created | No verified snapshot and no live volume: [recover manually](#recover-manually-from-a-snapshot-human) |
| `newer_unverified_snapshot` | Nothing created | A completed snapshot newer than the latest verified one exists: find its cycle and the alert that left it, then decide by hand (recover choosing a snapshot, or delete the unverified one after confirming; it goes to the Recycle Bin) |
| `ambiguous_volumes` | Nothing changed | More than one live volume per role: keep the right one and remove the `AgentHostInstance` tag from the other after snapshotting it; never delete without a snapshot |
| `size_too_small` | Nothing created | Raise `root_volume_gb` or `data_volume_gb` to at least the snapshot size, apply and retry |
| `create_failed` | Snapshots untouched; maybe a volume in `error` | Retry `make up`; delete only an `error` volume that holds no data |
| `available_timeout`, `attach_timeout` | New volumes may be left loose | Retry `make up` (it reattaches live volumes) or run a reconcile (it parks them) |
| `start_failed`, `start_timeout` | Volumes attached (they bill) | Retry `make up`; on `InsufficientInstanceCapacity` wait; if you give up, run a reconcile to park them |
| `aws_error` | Depends on the phase; never deletes | Read `Error.Code` in the alert (IAM, throttling) and retry |
| `internal` | Never deletes | Read the logs of `/aws/lambda/<name>-parking-ops` and run a reconcile |

#### Retention alerts

The alert "agent-host snapshot retention needs attention" comes from the
[snapshot retention](#snapshot-retention), not from the data cycle: the execution
still succeeds and `DataState` is untouched.

| Reason in the alert | Meaning | What to do |
| --- | --- | --- |
| `frozen:newer_unverified_snapshot` (or another `frozen:<code>`) | A role has an anomaly the restore would also reject; nothing of that role was deleted | Resolve the code in the table above (usually an unverified snapshot newer than the last verified one) |
| `in_use` | AWS refused to delete a snapshot another resource uses | Tag it `AgentHostRetain=hold` or resolve the dependency |
| `lock_lost`, `aws_error:<code>` | Another execution took the lock or AWS failed mid-run | Nothing to do: it is retried the next day |
| `invalid_input`, `lock_not_owned`, `invalid_config`, `invariant` | A bug or a wrong variable; nothing was deleted | Open an issue with the execution link |

### Snapshot retention

The reconcile (daily at 09:00 UTC by default, and any manual reconcile) ends by
deleting old cycle snapshots, per role (`root` and `data`). It keeps:

- the newest verified snapshot (never deleted) and the one the next restore would choose;
- the newest `volume_parking_keep_last` verified snapshots (default 3);
- the newest verified snapshot of each of the last `volume_parking_keep_daily_days`
  UTC days (default 7);
- anything protected: snapshots listed in `last_verified_snapshots`, those of a cycle
  in progress, those a live volume was created from, and any snapshot tagged
  `AgentHostRetain` (any value).

It never touches a snapshot that is not `completed` and verified, or that lacks the
tags `AgentHostParking=cycle`, `ManagedBy=agent-host-parking`, `Project` and
`AgentHostInstance`: DLM snapshots, manual ones and other projects' are ignored by
construction. A role with a snapshot newer than its latest verified one is frozen
and alerts. At most 20 snapshots are deleted per run, oldest first. It plans twice
with fresh reads, checks it still owns the lock before each delete (it stops and
leaves the rest for the next run if a restore is waiting) and rereads each snapshot
right before deleting it. A reconcile that finds the lock busy skips it, and with
the triggers off (kill switch) there is no daily retention.

A deleted snapshot stays 7 days in the Recycle Bin, where it still bills. The rule
of never deleting the latest verified snapshot does not depend on the Recycle Bin.

Dry run: `volume_parking_retention_dry_run = true` plans and records without
deleting. The last result (what was deleted or would be, kept counts, frozen roles
and errors) is in the state item. If a run aborts after deleting something, the
item still records what was deleted, plus an `aborted:<error>` entry in `errors`;
if it aborts before deleting anything, the item keeps the previous run and the SNS
alert is the only signal:

```sh
aws dynamodb get-item --table-name agent-host-parking --consistent-read --key '{"pk":{"S":"state"},"sk":{"S":"current"}}' --query Item.last_retention
```

Hold a snapshot (the seed, a validation, one recovered from the bin) and release it:

```sh
aws ec2 create-tags --resources <snapshot-id> --tags Key=AgentHostRetain,Value=hold
aws ec2 delete-tags --resources <snapshot-id> --tags Key=AgentHostRetain
```

Recycle Bin: list, recover and protect right away so the next retention does not
delete it again:

```sh
aws ec2 list-snapshots-in-recycle-bin
aws ec2 restore-snapshot-from-recycle-bin --snapshot-id <snapshot-id>
aws ec2 create-tags --resources <snapshot-id> --tags Key=AgentHostRetain,Value=hold
```

### Recover manually from a snapshot (human)

First retry with the state machine: `make up`, or a manual restore (the second
command above). Only if that cannot work:

1. Stop the triggers (kill switch level 1 below) so nothing competes with you.
2. Confirm the instance is `stopped`, no execution is RUNNING and the lock is free
   (commands in [How the cycle works](#how-the-cycle-works)).
3. Find the zone and the sizes:

   ```sh
   aws ec2 describe-instances --instance-ids <instance-id> --query 'Reservations[0].Instances[0].Placement.AvailabilityZone' --output text
   terraform -chdir=envs/prod output -json volume_parking
   ```

4. Look for live volumes. If there is one per role, attach it (step 6) instead of
   creating another; never duplicate a volume:

   ```sh
   aws ec2 describe-volumes --filters Name=tag:AgentHostInstance,Values=<instance-id> --query 'Volumes[].[VolumeId,State,Size,Tags[?Key==`AgentHostRole`]|[0].Value]' --output table
   ```

5. Choose, per role, the newest verified snapshot (repeat with `root`):

   ```sh
   aws ec2 describe-snapshots --owner-ids self --filters Name=tag:AgentHostInstance,Values=<instance-id> Name=tag:AgentHostRole,Values=data Name=tag:AgentHostParking,Values=cycle Name=status,Values=completed --query 'reverse(sort_by(Snapshots,&StartTime))[].[SnapshotId,StartTime,VolumeSize,Tags[?Key==`AgentHostVerified`]|[0].Value]' --output table
   ```

   Prefer one with `AgentHostVerified`. If a newer unverified one exists, understand
   why before choosing. The snapshot must belong to this instance and the target size
   must be at least its `VolumeSize`.
6. Create and attach the volumes (root at `/dev/sda1`, data at `/dev/sdg`) with the
   tags the state machine uses, so the next park recognizes them. Use the names of
   `volume_parking.root_volume_name` and `data_volume_name` and the sizes of the
   `volume_parking` output; the root takes `AgentHostRole=root` and `/dev/sda1`:

   ```sh
   aws ec2 create-volume --snapshot-id <snapshot-id> --availability-zone <az> --volume-type gp3 --size <data_volume_gb> --encrypted --kms-key-id alias/agent-host --tag-specifications 'ResourceType=volume,Tags=[{Key=Name,Value=agent-host-data},{Key=Project,Value=agent-host},{Key=ManagedBy,Value=agent-host-parking},{Key=AgentHostInstance,Value=<instance-id>},{Key=AgentHostRole,Value=data},{Key=AgentHostSourceSnapshot,Value=<snapshot-id>}]'
   aws ec2 wait volume-available --volume-ids <volume-id>
   aws ec2 attach-volume --volume-id <volume-id> --instance-id <instance-id> --device /dev/sdg
   aws ec2 wait volume-in-use --volume-ids <volume-id>
   ```

7. Start the instance with `aws ec2 start-instances --instance-ids <instance-id>`,
   then run `make status` and, on the host, check a known marker and
   `findmnt -rn -o SOURCE,UUID,LABEL,SIZE --mountpoint /home/agent`.
8. Re-enable the triggers. The next stop makes a normal park.

Never delete snapshots during a recovery, never use a snapshot of another instance
and always encrypt with the project key (`alias/<name>`).

### Kill switch: pause parking and go back to live volumes (human)

- **Level 1, immediate, no Terraform.** Disable both rules:

  ```sh
  aws events disable-rule --name agent-host-parking-stopped
  aws events disable-rule --name agent-host-parking-reconcile
  ```

  A stop then leaves the volumes attached, there is no reconcile or retention, and
  starts still go through the restore (which reuses live volumes). Undo it with
  `aws events enable-rule` on both names or with the next apply. The design of #60
  also allows setting the String parameter `/agent-host/config/volume_parking` to
  anything but `enabled` in the Systems Manager console: park and reconcile then end
  as `disabled`, and the next apply restores it.
- **Level 2, persistent.** Set `volume_parking_triggers_enabled = false` in
  `envs/prod/terraform.tfvars` and apply after review (an in-place update of the two
  rules).
- **Back to live volumes.** With level 1 or 2 active, `make up` restores once and from
  then on the volumes stay alive at every stop. That costs about 10.40 USD/month for
  130 GiB even while stopped. DLM stays disabled, so back up with a manual snapshot
  without the cycle tags:

  ```sh
  aws ec2 create-snapshot --volume-id <volume-id> --description 'agent-host data manual' --tag-specifications 'ResourceType=snapshot,Tags=[{Key=Name,Value=agent-host-data-manual},{Key=Project,Value=agent-host}]'
  ```

  Do not use `create-snapshots --copy-tags-from-source`: it would copy
  `AgentHostInstance` and `AgentHostRole`.
- **Resume.** Re-enable the rules (or set `true` and apply) and run a manual reconcile
  with the host stopped: it parks the live volumes.
- **Full rollback to Terraform-managed volumes** is not automated. Do not set
  `enable_volume_parking = false` on an activated deployment: the plan fails on
  purpose because of `prevent_destroy` on the table and the Recycle Bin rule, and it
  must not be forced. It needs a new issue (import the live volumes, re-enable DLM
  and the `Snapshot=daily` tag) and human review.

### Check for orphaned volumes and hidden costs

With the host `parked` expect the following. Use the commands from time to time and
after any failure:

- Project volumes: none. One in `available` is an orphan: run a reconcile (it parks it)
  instead of deleting it.

  ```sh
  aws ec2 describe-volumes --filters Name=tag:Project,Values=agent-host --query 'Volumes[].[VolumeId,State,Size,CreateTime,Tags[?Key==`AgentHostRole`]|[0].Value]' --output table
  aws ec2 describe-volumes --filters Name=status,Values=available --output table
  ```

- Cycle snapshots: at most twice (`volume_parking_keep_last` plus
  `volume_parking_keep_daily_days`), plus protected ones.

  ```sh
  aws ec2 describe-snapshots --owner-ids self --filters Name=tag:AgentHostParking,Values=cycle Name=tag:AgentHostInstance,Values=<instance-id> --query 'length(Snapshots)'
  aws ec2 describe-snapshots --owner-ids self --filters Name=tag:Project,Values=agent-host --query 'Snapshots[].[SnapshotId,StartTime,VolumeSize,Tags[?Key==`AgentHostParking`]|[0].Value]' --output table
  aws ec2 list-snapshots-in-recycle-bin
  ```

  The second command also lists the snapshots outside the cycle (DLM and the manual
  ones of #53), which retention never touches. The Recycle Bin should only hold
  what retention deleted in the last 7 days.
- Failed executions and a stuck lock (commands in [How the cycle works](#how-the-cycle-works)),
  and the last retention result, whose `errors` must be empty (previous section).
- Volumes created with a volume initialization rate (fast start) only when someone
  asked for it: [control-app.md](control-app.md#volume-parking-62).
- Optionally, Cost Explorer grouped by `USAGE_TYPE` with the `Project` tag:
  `EBS:VolumeUsage.gp3` should be about the running hours times 130 GiB, and
  `EBS:SnapshotUsage` should match the [README estimate](../README.md#estimated-cost).

### DLM and pre-parking snapshots

With the flag on, the DLM policy is `DISABLED`, not removed: it keeps the snapshots it
already took and rotates nothing. Retention and its IAM role never touch those
snapshots (they carry no `AgentHostParking` tag), and they are not in the Recycle Bin,
so deleting them is permanent. Delete them by hand only after the validation window
of the activation (#64), suggested at 7 days, with at least two successful park and
restore cycles and one verified snapshot per role (step 8 of the
[activation runbook](volume-parking-activation.md#8-cleanup-and-measured-cost)):

```sh
aws ec2 describe-snapshots --owner-ids self --filters Name=tag:Snapshot,Values=daily Name=tag:Project,Values=agent-host --query 'Snapshots[].[SnapshotId,StartTime,VolumeId]' --output table
aws ec2 describe-volumes --filters Name=snapshot-id,Values=<snapshot-id>
aws ec2 delete-snapshot --snapshot-id <snapshot-id>
```

Check that no existing volume was created from a snapshot before deleting it, and
delete them one by one.

### Seed

The activation procedure (tagging the live volumes and the first `seed` execution) is
in [volume-parking-activation.md](volume-parking-activation.md#4-seed) and in
[modules/parking/README.md](../modules/parking/README.md#seed-procedure-for-64).
Tag the seed snapshots `AgentHostRetain=hold` during the validation of #64 and release
them when it ends.

## First-use acceptance (human)

These checks are pending until performed on the real host. Local tests do not
validate AWS/SSM timing, relay, pairing, actual metrics, snapshots or EC2 shutdown.

1. Copy/review non-secret bootstrap variables, initialize bootstrap and review
   its plan; a human or explicitly authorized operator applies it and generates
   `envs/prod/backend.hcl`. Initialize prod with that backend, review its plan
   and apply under that authorization. Never commit
   local tfvars, backend configuration, state or secrets.
2. After the apply, create the secrets listed in `secret_parameter_names` with
   the helpers (runtime password, chosen agents' authentication and the
   optional remote-start token) outside the repository. Run `./bin/agent-host refresh-config`, confirm region/ports and
   that the initial instance is still online in SSM, then `make provision`.
   Verify secret materialization without printing values. Order: authorized
   apply (bundle with `setup-v2`), `make up` (or start the host manually and wait
   for SSM `Online` if health fails because secrets are still pending),
   `make provision`, then `make setup`.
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
6. With volume parking, accept the park and restore cycle on the real host as
   described in the [activation runbook](volume-parking-activation.md) (#64): two park/restore rounds, the phases in
   [Volume parking](#phases), the checks of
   [Check for orphaned volumes and hidden costs](#check-for-orphaned-volumes-and-hidden-costs)
   and a retention dry run.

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

## Upgrade the runtime version

For Paseo, the effective default is `RUNTIME_DEFAULT_VERSION` in
`host/runtimes/paseo/manifest.env`; `agent_host_runtime_version` in tfvars only
overrides it temporarily (for example for a rollback).

1. Review the upstream changelog for log, CLI, systemd, data path and relay
   changes; adapt the adapter and fixtures in the same PR.
2. Add the version to `host/runtimes/paseo/checksums.txt`. Read the integrity of
   both packages with `npm view @getpaseo/cli@<v> dist.integrity` and
   `npm view @getpaseo/server@<v> dist.integrity`, and cross-check the CLI with
   `curl -fsSL https://registry.npmjs.org/@getpaseo/cli/-/cli-<v>.tgz | openssl dgst -sha512 -binary | base64`.
   Then set `RUNTIME_DEFAULT_VERSION` (or `agent_host_runtime_version` for a
   temporary override). Keep the previous version pinned for rollback.
3. Merge through the pipeline.
4. Optional but recommended before crossing a data migration (Paseo 0.19 added
   `paseo.db`): take a manual snapshot of the data volume; see "Snapshots and data".
5. Authorized deployment: review the plan; expect only
   `aws_s3_object.host_bundle` replaced (create-before-destroy, needs human
   approval) and in-place updates of `aws_ssm_parameter.bundle_key` and
   `aws_ssm_parameter.config["runtime_version"]`; then apply.
6. With no running agents: `make hold ARGS=1h`, then `make provision`; expect
   `installed paseo <v>`.
7. Run the runtime's host verification (see "Upgrade verification on the host"
   in `host/runtimes/paseo/README.md`).
8. Rollback: set `agent_host_runtime_version` to the previous pinned version in
   tfvars, merge, apply under authorization (only the SSM `runtime_version`
   parameter changes), `make hold ARGS=1h` and `make provision`. For a full
   rollback, revert the squash commit instead. A newer Paseo may have migrated
   data (`paseo.db`) that the old version cannot read; restore the snapshot from
   step 4 if the exact previous state is needed.

Updating Paseo from inside the app fails with `EROFS` by design (`/usr` belongs to
root and the unit uses `ProtectSystem=full`): this procedure is the supported path.

## Connection

- `make ssh`: SSM shell. The CLI also prints the `~/.ssh/config` snippet.
- `make tunnel ARGS=6767`: port-forward the runtime port.
- `make connect`: interactive pairing (QR). `./bin/agent-host connect --info`
  prints commands without the sensitive pairing link.
- All of these require a running host with SSM Online; otherwise run `make up`.
- Paseo 0.22+ requires the daemon password for clients that use the SSM tunnel
  to `127.0.0.1:6767`; relay pairing is unchanged.

## Cost

On-demand `m7g.large` ≈ `estimated_hourly_usd` while running; no NAT, EIP or
endpoints. EBS and snapshots bill while stopped. The budget alerts at 80 %
actual and 100 % forecast when `alert_email` is set. The default monthly
budget is $20 (stopped baseline about 7.50 USD with live volumes, about 2.70–3.00 USD with
volume parking; see the [README](../README.md#estimated-cost)).

Pass `alert_email` on every plan; see [Deploy](#deploy-plan-and-apply).

The missing-heartbeat safety net (alarm `<name>-heartbeat`) stops the host through
the `<name>-heartbeat-stop` Lambda (`lambda/stop.py`, `ec2:StopInstances` on the
host only, 14-day CMK-encrypted logs), not through the EC2 automate action. The
host installs AWS CLI v2 from the official installer at first boot because
Ubuntu 24.04 has no `awscli` apt package.

The alarms `<name>-heartbeat`, `<name>-cpu-idle` and `<name>-control-auth-failed`
and the EC2 state changes notify the SNS topic `<name>-alerts`, which is
encrypted with the CMK.

After the first apply, verify with a manual stop/start that the email arrives
and `FailedInvocations` of the `<name>-ec2-state-change` rule stays at 0. If
EventBridge delivery fails, remove the `aws:SourceAccount` condition from the
`AllowEventBridgePublish` statement of the topic policy
(`modules/host/observability.tf`), keeping `aws:SourceArn`. If CloudWatch alarm
delivery fails with KMS AccessDenied, remove `aws:SourceArn` from the
`AllowCloudWatchAlarmsViaSns` key policy statement first.

## Deploy (plan and apply)

Deploying requires an explicit user request (see the next section). Pass
`alert_email` without committing it:

- `export TF_VAR_alert_email='<email>'` before `terraform plan` / `make plan`, or
- `envs/prod/local.auto.tfvars` with `alert_email = "<email>"` (gitignored through
  `*.tfvars`; check with `git check-ignore -v envs/prod/local.auto.tfvars`).
- Never in `terraform.tfvars`. Without it the `alert_email_configured` check
  warns and the plan removes the SNS email subscription and the budget
  notifications: do not apply.

```sh
terraform plan -out=prod.tfplan
terraform apply prod.tfplan
```

Apply soon after planning, do not rotate secrets in between, and delete
`prod.tfplan` afterwards (it contains state values).

The plan does not replace a stopped instance because `associate_public_ip_address`
is in `ignore_changes` (AWS releases the public IP while stopped, so the provider
reads `false` on a ForceNew attribute). Secret SecureStrings are not
managed by Terraform, so a plan never shows or re-puts them.

### Pre-apply checklist

All items must hold; otherwise do not apply.

1. Account: verify the profile with `aws sts get-caller-identity`; do not paste
   the account ID in PRs or issues.
2. Instance: note whether it is `running` or `stopped`; the plan shows no change
   to `module.host.aws_instance.host` in either state.
3. Secrets: the plan contains no `aws_ssm_parameter` of type SecureString and no
   `removed` block with `destroy = true`. Only the one-time #18 migration shows
   the 8 former secret resources as `will no longer be managed by Terraform`;
   that is a forget, not a destroy. Read-only key check:

   ```sh
   aws ssm describe-parameters \
     --parameter-filters Key=Name,Option=BeginsWith,Values=/agent-host/ \
     --query "Parameters[?Type=='SecureString'].[Name,KeyId]" --output table
   ```

   Every `KeyId` is `alias/agent-host` or the CMK ARN behind it, never
   `alias/aws/ssm`.
4. Alerts: no `alert_email_configured` warning; nothing destroys
   `aws_sns_topic_subscription.email[0]` or drops a budget `notification`.
5. Other changes: only those explained by merged PRs. Replacing
   `aws_s3_object.host_bundle` (create-before-destroy, the key changes with the
   bundle hash) is the only expected replacement and needs explicit human
   approval; any other destroy or replace blocks the apply. The one-time #53
   migration shows `module.host.aws_ebs_volume.data` and
   `module.host.aws_volume_attachment.data` as `will no longer be managed by
   Terraform` (forget, not destroy) and creates `aws_ebs_volume.data_v2` and
   `aws_volume_attachment.data_v2`; any destroy or replace of a volume or of the
   instance blocks the apply. See
   [Shrink the data volume](#shrink-the-data-volume-53-human). With volume parking,
   the #63 apply with `enable_volume_parking = false` changes nothing (the module has
   no resources and DLM stays `ENABLED`). Activating volume parking (#64) is a guided
   procedure: follow [volume-parking-activation.md](volume-parking-activation.md) and run
   `scripts/plan-guard.sh` on every saved plan; it forgets `data_v2` and its attachment,
   creates the parking module and destroys or replaces nothing. A create of any
   `aws_ebs_volume` or `aws_volume_attachment` blocks the apply.
6. Redaction: never share plan output without redacting account IDs, ARNs and
   emails.

## Migrate secrets out of the Terraform state (#18, human)

One-time migration for an environment whose state still holds the former
secret resources. It needs an explicit user authorization with a verified
profile and account and `export AWS_PAGER=""`; the agents pipeline never runs
it. Terraform only forgets the 8 former resources: no parameter is written,
re-encrypted or deleted.

0. Before (read-only). Note each SecureString name and version to compare
   afterwards; no value is printed:

   ```sh
   aws ssm describe-parameters --parameter-filters Key=Name,Option=BeginsWith,Values=/agent-host/ \
     --query "Parameters[?Type=='SecureString'].[Name,Version,KeyId]" --output text | sort >before.txt
   ```

   To know which secrets hold a real value, run the length/placeholder query
   from [Secrets](#secrets) on each one. Only those need rotation in step 5.
1. `terraform -chdir=envs/prod init -backend-config=backend.hcl`, with
   `TF_VAR_alert_email` set as usual.
2. Plan with `terraform -chdir=envs/prod plan -out=prod.tfplan`. Expected in
   prod: `0 to add, 0 to change, 0 to destroy` (recent Terraform versions add
   `8 to forget`) and exactly these instances marked as "will no longer be
   managed by Terraform", never destroyed:
   `module.host.aws_ssm_parameter.common_secret["anthropic_api_key"]`,
   `["claude_code_oauth_token"]`, `["gh_token"]`, `["openai_api_key"]`,
   `module.host.aws_ssm_parameter.runtime_secret["daemon_password"]`,
   `module.host.aws_ssm_parameter.remote_start_token[0]`,
   `module.control_app[0].aws_ssm_parameter.token` and
   `module.control_app[0].aws_ssm_parameter.session_key`. No change in IAM
   policies, the Lambdas (`TOKEN_PARAM_NAME`), `aws_instance.host` or the
   bundle beyond what merged PRs explain. Any destroy, replace or update of a
   secret: do not apply.
3. Apply and always delete the plan, even if you abort: it embeds the previous
   state with secrets.

   ```sh
   terraform -chdir=envs/prod apply prod.tfplan; rm -f envs/prod/prod.tfplan
   ```

4. Verify. The state check from
   [Secrets and the Terraform state](#secrets-and-the-terraform-state) must
   print `0`. `terraform -chdir=envs/prod state list` must list none of
   `common_secret`, `runtime_secret`, `remote_start_token` or the control app
   `token`/`session_key`. Repeat step 0 into `after.txt` and run
   `diff before.txt after.txt`: no difference means no write or deletion.
   Delete both files. `terraform -chdir=envs/prod plan` must show `No changes`.
5. Rotate only the secrets that held a real value (a parameter that never had
   one has nothing to revoke). Do it after step 4 so the new values never reach
   a state. Create each new credential at its provider, store it with
   `put_agent_secret` (or `put_control_secret` for `/agent-host/control/*`) and
   revoke the old one: the GitHub PAT `gh_token`, the `anthropic_api_key` and
   `openai_api_key`, the `claude_code_oauth_token` (new token from
   `claude setup-token` on your workstation), the remote-start token
   (`put_agent_secret /agent-host/remote-start/token --generate`, then update the
   Shortcut; the old one stops working within 5 minutes), the runtime
   `daemon_password` (`--generate`, then `make up` and `make provision`, and pair
   the clients again if the runtime asks) and the control app `token` and
   `session_key` (sessions drop within 5 minutes). Finish with
   `make provision` while the host is on and verify each one with the
   length/placeholder query, never printing values.
6. Optional immediate cleanup of old state versions (destructive, human only).
   The bootstrap lifecycle rule (#48) already deletes noncurrent state versions
   `state_noncurrent_version_days` days (default 30) after they are replaced,
   plus expired delete markers and incomplete uploads; this step only shortens
   that window. Trade-off: once deleted, an older state can no longer be
   restored after a bad apply. After steps 4 and 5 the old versions
   only hold revoked secrets, so deleting them is defense in depth. List them;
   the current version (`IsLatest`) does not appear and must be the one checked
   in step 4:

   ```sh
   bucket=$(sed -n 's/^bucket *= *"\(.*\)"$/\1/p' envs/prod/backend.hcl)
   key=envs/prod/terraform.tfstate
   aws s3api list-object-versions --bucket "$bucket" --prefix "$key" \
     --query "Versions[?Key=='$key' && !IsLatest].[VersionId,LastModified]" --output text
   ```

   Then, as an explicit human action:

   ```sh
   aws s3api list-object-versions --bucket "$bucket" --prefix "$key" \
     --query "Versions[?Key=='$key' && !IsLatest].VersionId" --output text | tr '\t' '\n' |
     while IFS= read -r v; do
       [ -n "$v" ] && [ "$v" != None ] && aws s3api delete-object --bucket "$bucket" --key "$key" --version-id "$v" --query VersionId --output text
     done
   ```

   Also delete local copies that may hold secrets: `*.tfplan`,
   `errored.tfstate` and saved `state pull` or `show -json` output. Do not touch
   the `.tflock` lock or the current version.
7. Rollback. Before step 3, do not apply and delete the plan. If the apply
   fails midway, the state stays on the old or the new version and the SSM
   parameters are never touched: repeat step 2. Managing the secrets with
   Terraform again would need `import` blocks and would put the values back in
   the state, so it is ruled out without an explicit human decision.

## Shrink the data volume (#53, human)

Historical (#53): written for the Terraform-managed `data_v2`, which prod forgot when
volume parking was activated (#64). With the flag off the managed volume is now
`data_live`.

**Historical context.** This runbook applies only to hosts with live volumes. With
volume parking the data size is `data_volume_gb` at every restore and the filesystem
grows online (#61); EBS does not restore a snapshot onto a smaller volume
(`size_too_small`), so shrinking the data with parking would need a copy like this
one over restored volumes and a new issue.

One-time migration of an already deployed host from the original 100 GiB data
volume to the 30 GiB `aws_ebs_volume.data_v2`. EBS volumes cannot shrink in
place, so the new volume is created beside the old one, the data is copied, and
the old volume is retired by hand. Terraform never destroys or detaches the old
volume: it only forgets it through `removed { lifecycle { destroy = false } }`.

A human runs this with the authorized account and profile (`export
AWS_PROFILE=<profile>`). Host commands run as root with bash: open the
SSM session (`make ssh` or `aws ssm start-session`), which starts `sh` as
`ssm-user`, and run `sudo -i` first (the `${VAR/-/}` expansions below are bash
only). Stand in `/`. Placeholders: `<old-volume-id>`,
`<new-volume-id>`, `<instance-id>`, `<profile>`. Never paste real IDs, profiles
or account IDs in PRs or issues. A fresh deployment has no old volume: the
`removed` blocks do nothing and `make provision` formats the blank 30 GiB disk
the normal way.

The merge does not deploy. Until the cutover below, the host keeps mounting the
old volume (fstab by UUID, exact label `agent-host-data`) even though the new
one is attached and blank.

### Before the apply

1. Run `make up`, then on the host `df -h /home/agent` and
   `du -sxh /home/agent`. If usage exceeds about 20 GiB, set `data_volume_gb`
   (a whole number >= 20 that leaves at least 50 % free after the copy) in
   `envs/prod/terraform.tfvars` before planning.
2. On the workstation capture the old ID and keep it outside the repository:
   `OLD_VOL=$(terraform -chdir=envs/prod output -raw data_volume_id)`.
3. Take a manual snapshot and wait for it to complete:

   ```sh
   SNAP=$(aws ec2 create-snapshot --volume-id "$OLD_VOL" \
     --description 'agent-host data before shrink (#53)' \
     --tag-specifications 'ResourceType=snapshot,Tags=[{Key=Name,Value=agent-host-data-pre-53},{Key=Project,Value=agent-host}]' \
     --query SnapshotId --output text)
   aws ec2 wait snapshot-completed --snapshot-ids "$SNAP"
   ```

### Apply

4. Review the plan with the [pre-apply checklist](#pre-apply-checklist). It must
   show exactly: 2 create (`aws_ebs_volume.data_v2`,
   `aws_volume_attachment.data_v2`), 2 forget (`aws_ebs_volume.data`,
   `aws_volume_attachment.data`, shown as `will no longer be managed by
   Terraform`) and in-place updates of the SSM `data_volume_gb` parameter, the
   budget and the control app `EBS_GB`. Zero destroy or replace;
   `aws_instance.host` unchanged. Apply the saved plan. The host may be running
   or stopped; hot attachment is supported.
5. Capture the new ID: `NEW_VOL=$(terraform -chdir=envs/prod output -raw
   data_volume_id)` and check that `NEW_VOL` differs from `OLD_VOL`. Rename the
   old volume so they are not confused (keep its `Snapshot=daily` tag until it
   is deleted):
   `aws ec2 create-tags --resources "$OLD_VOL" --tags Key=Name,Value=agent-host-data-retired`.

### Copy on the host

6. Start from a fresh boot: `make down`, wait until the instance is `stopped`
   (`make status`), then `make up`. A host that has been on for hours would
   leave less than the 3 h hold before `max_uptime_hours` (12 h) cuts the copy;
   if you skip the restart, check `uptime` and proceed only with at least 4 h
   of margin. Then run `make hold ARGS=3h`. A hold does not outlast
   `max_uptime_hours` and is lost if the host reboots, so start soon after
   boot.
7. On the host, with the IDs replaced:

   ```sh
   cd /
   OLD_VOL=<old-volume-id>; NEW_VOL=<new-volume-id>
   OLD_DEV=$(readlink -f "/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_${OLD_VOL/-/}")
   NEW_DEV=$(readlink -f "/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_${NEW_VOL/-/}")
   findmnt -rn -o SOURCE --mountpoint /home/agent   # must print $OLD_DEV
   lsblk -b -dn -o SIZE "$NEW_DEV"                   # data_volume_gb x 1073741824
   blkid -p "$NEW_DEV"; echo "rc=$?"                 # rc=2: no signature
   ```

   If anything differs, stop and do not format.
8. Format the new volume with a temporary label and mount it aside. The label
   does not match `agent-host-data`, so provisioning never sees two data
   volumes. An ext4 label holds at most 16 characters: `mkfs.ext4` and
   `e2label` truncate longer ones with only a warning (`agent-host-data-new`
   would become `agent-host-data-`). The temporary labels are therefore
   `agent-host-new` for the new volume and `agent-host-old` for the old one
   (step 12); the `/mnt/...` directories are paths, not labels:

   ```sh
   mkfs.ext4 -L agent-host-new "$NEW_DEV"
   install -d /mnt/agent-host-data-new
   mount "$NEW_DEV" /mnt/agent-host-data-new
   df -B1 --output=used /home/agent; df -B1 --output=avail /mnt/agent-host-data-new
   ```

   Used must be below 80 % of available.
9. Hot copy with the runtime up:
   `rsync -aHAX --numeric-ids --delete /home/agent/ /mnt/agent-host-data-new/`.
10. Quiesce. Masking the unit has no effect here because it lives in
    `/etc/systemd/system`, so block restarts with a temporary drop-in under
    `/run` (it disappears on reboot). `agent-host-idle-check` restarts the
    runtime after repeated probe failures; the drop-in makes that restart fail
    until step 12 or a rollback removes it:

    ```sh
    install -d /run/systemd/system/agent-host-runtime.service.d
    printf '[Unit]\nRefuseManualStart=yes\n' > /run/systemd/system/agent-host-runtime.service.d/53-migration.conf
    systemctl daemon-reload
    systemctl stop agent-host-runtime.service
    systemctl show -p RefuseManualStart agent-host-runtime.service   # must print RefuseManualStart=yes
    ! systemctl start agent-host-runtime.service                      # must be refused
    ```

    Close sessions of the `agent` user, and check that `pgrep -u agent` and
    `fuser -vm /home/agent` print nothing. Do not kill processes with `fuser`.
11. Final copy and verification:

    ```sh
    rsync -aHAX --numeric-ids --delete /home/agent/ /mnt/agent-host-data-new/
    rsync -aHAXn --numeric-ids --delete --checksum --itemize-changes /home/agent/ /mnt/agent-host-data-new/   # must print nothing
    find /home/agent -xdev | wc -l; find /mnt/agent-host-data-new -xdev | wc -l   # equal
    stat -c '%u:%g %a' /home/agent /mnt/agent-host-data-new                       # equal
    ```

    On any difference repeat steps 10 and 11 (confirm that
    `systemctl show -p RefuseManualStart agent-host-runtime.service` still
    prints `yes` and the runtime is stopped) or go to Rollback A.

### Cutover

12. Swap labels and drop the old fstab line:

    ```sh
    cd /
    umount /mnt/agent-host-data-new
    umount /home/agent
    OLD_UUID=$(blkid -p -o value -s UUID "$OLD_DEV")
    e2label "$OLD_DEV" agent-host-old
    e2label "$NEW_DEV" agent-host-data
    cp -p /etc/fstab /etc/fstab.pre-53
    sed -i "\|^UUID=${OLD_UUID}[[:space:]]\{1,\}/home/agent[[:space:]]|d" /etc/fstab
    grep -n '/home/agent' /etc/fstab   # must print nothing
    rm -f /run/systemd/system/agent-host-runtime.service.d/53-migration.conf
    rmdir --ignore-fail-on-non-empty /run/systemd/system/agent-host-runtime.service.d
    systemctl daemon-reload
    ```

    Removing the drop-in before `make provision` is required: with it in place
    provisioning cannot start the runtime. `make provision` starts the runtime again once the new volume is mounted.
    If the relabel is left half done (no `agent-host-data` label), the mount
    helper sees a data-sized disk with an ext4 signature and aborts; it never
    formats.
13. On the workstation run `make provision`. It mounts by label and UUID,
    writes fstab and `/etc/agent-host/data-volume.env` and restarts the runtime.

### Validate

14. On the host, `findmnt -rn -o SOURCE,UUID,LABEL,SIZE --mountpoint /home/agent`
    shows `$NEW_DEV`, label `agent-host-data` and about 30G. `DATA_UUID` in
    `/etc/agent-host/data-volume.env` equals the new UUID, fstab has a single
    `/home/agent` line with that UUID, a known marker file and `~/.paseo` are
    present, and `make status` is healthy.
15. Run `make down` and `make up`, then repeat step 14 (persistence and
    mount-before-runtime ordering). Open a real agent session.
16. Wait for at least one completed DLM snapshot of the new volume:
    `aws ec2 describe-snapshots --owner-ids self --filters Name=volume-id,Values="$NEW_VOL" --query 'Snapshots[?State==`completed`].SnapshotId'`.

### Rollback

- **A. Before the cutover** (failure in steps 7-11): `umount
  /mnt/agent-host-data-new`, remove the drop-in
  (`rm -f /run/systemd/system/agent-host-runtime.service.d/53-migration.conf`),
  run `systemctl daemon-reload` and then `systemctl start
  agent-host-runtime.service`.
  The old volume was not touched. Retry from step 8; reformat the new volume
  only after `findmnt` confirms it is unmounted and is `$NEW_DEV`.
- **B. After the cutover, old volume still attached.** If anything was written
  to the new volume after the cutover and must be kept, copy it back first:
  create the step 10 drop-in again and stop the runtime, mount the old
  volume aside (`install -d /mnt/agent-host-data-old && mount "$OLD_DEV"
  /mnt/agent-host-data-old`), run `rsync -aHAX --numeric-ids --delete
  /home/agent/ /mnt/agent-host-data-old/` and `umount
  /mnt/agent-host-data-old`. Otherwise those writes are lost. Then swap the
  labels back:

  ```sh
  cd /
  install -d /run/systemd/system/agent-host-runtime.service.d
  printf '[Unit]\nRefuseManualStart=yes\n' > /run/systemd/system/agent-host-runtime.service.d/53-migration.conf
  systemctl daemon-reload
  systemctl stop agent-host-runtime.service
  umount /home/agent
  e2label "$NEW_DEV" agent-host-new
  e2label "$OLD_DEV" agent-host-data
  cp -p /etc/fstab.pre-53 /etc/fstab
  rm -f /run/systemd/system/agent-host-runtime.service.d/53-migration.conf
  rmdir --ignore-fail-on-non-empty /run/systemd/system/agent-host-runtime.service.d
  systemctl daemon-reload
  ```

  and run `make provision`.
- **C. Old volume detached but not deleted:** `aws ec2 attach-volume
  --volume-id "$OLD_VOL" --instance-id <instance-id> --device /dev/sdf`, then B.
  Recompute `OLD_DEV` on the host as in step 7 (the ID is unchanged but the
  device name may differ).
- **D. Old volume deleted:** create a volume from the manual or a DLM snapshot in
  the host AZ (`aws ec2 create-volume --snapshot-id <snapshot-id>
  --availability-zone <az> --volume-type gp3 --encrypted --kms-key-id
  alias/agent-host --tag-specifications
  'ResourceType=volume,Tags=[{Key=Name,Value=agent-host-data},{Key=Project,Value=agent-host},{Key=ManagedBy,Value=terraform},{Key=Snapshot,Value=daily}]'`),
  using the project CMK alias (`alias/<name>`, the one `envs/prod` reads,
  `agent-host` by default). `Snapshot=daily` is what DLM targets and `Project`
  is what the budget filter uses; add any extra `tags` from your tfvars too.
  Attach it at `/dev/sdf`, then set `OLD_VOL` to the restored volume ID and
  recompute `OLD_DEV` as in step 7 (both differ from the original), then B.
- Terraform: rollback does not touch the state. `data_v2` stays managed
  (attached, unmounted, about 2.40 USD/month). Abandoning the shrink for good
  (re-adopting the old volume with `import`) needs a new issue and human review;
  never destroy anything from Terraform for this.

### Retire the old volume

Preconditions, all of them: steps 14-16 passed; at least one stop/start cycle;
at least one completed DLM snapshot of the new volume; the agreed validation
window (suggested 7 days) has elapsed.

```sh
aws ec2 detach-volume --volume-id "$OLD_VOL"          # host stopped, or old volume unmounted
aws ec2 wait volume-available --volume-ids "$OLD_VOL"
FINAL=$(aws ec2 create-snapshot --volume-id "$OLD_VOL" --description 'agent-host data final (#53)' --query SnapshotId --output text)
aws ec2 wait snapshot-completed --snapshot-ids "$FINAL"
aws ec2 delete-volume --volume-id "$OLD_VOL"
```

DLM stops rotating snapshots of the deleted volume: delete the old volume's DLM
snapshots by hand (`aws ec2 delete-snapshot`) and, after 14 days, the pre-53 and
final snapshots. On the host you can delete `/etc/fstab.pre-53` and
`/mnt/agent-host-data-new`.

Cost of the migration: the old 100 GiB volume costs about 0.011 USD/hour while
it coexists (about 1.90 USD for a 7-day window); the hold adds about 0.09 USD per
hour. The migration month can cross the 80 % budget alert; that is expected.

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

## Handoff (Mac to host) and the way back

`make handoff` moves work you already committed on the Mac to an agent on the
host. It pushes the branch, starts the host if needed, and creates a workspace
on that branch with an agent that starts from your briefing.

```sh
make handoff BRANCH=feat/x BRIEF=/abs/path/brief.md
# optional: REPO=/abs/path/to/clone PROVIDER=claude/opus HOLD=4h TITLE='my title'
```

Relative `REPO`/`BRIEF` paths resolve from this repository's root; use absolute
paths, or run `bin/agent-host handoff --repo-dir . --brief brief.md --branch feat/x`
from the project (flags: `--repo-dir`, `--branch`, `--brief`, `--provider`,
`--hold`, `--title`; a flag wins over the matching `AGENT_HOST_HANDOFF_*`
variable, which wins over the default). Without `BRANCH` the current branch is
used. The provider defaults to `claude`, the hold to `4h`; `HOLD=none` or `0`
skips it and the maximum is `24h`.

Checks before any AWS call (a failure costs nothing and pushes nothing):
`origin` is a GitHub repository (https or ssh form, no userinfo), the branch is
not the default branch, the working trees that have the branch checked out are
clean (modified and untracked files, so commit them first), the briefing is a
text file of at most 16 KiB without obvious credentials (AWS keys, private
keys, GitHub, Anthropic, Slack tokens), and every value uses a strict alphabet.
Then the branch is pushed with a plain `git push` if origin does not already
have the same commit; a rejected push stops the handoff and never retries with
force. Only after that does the CLI start the host (about
`estimated_hourly_usd` per hour while it runs), check that the deployed bundle
has the handoff helper, apply the hold and run the helper over SSM Run Command.

On the host the helper runs as `agent` against the local daemon socket. It
clones the repository over HTTPS into `~/worktrees/<owner>/<repo>` if missing
(using the `gh` login from `make setup`), fetches the branch, and moves a lagging
local branch forward by fast-forward only. If the branch is already checked out
on the host (an earlier handoff) or diverged, it stops with a clear message
instead of resetting anything. Then it creates a `checkout-branch` workspace
and an agent with `--no-wait`, and prints the workspace and agent ids. Follow it
from the app already paired with the host over relay; the CLI never prints the
daemon password or pairing links. Registering the host as a connected host in the
desktop app is optional and manual (type the password in the app's daemon
password field, never on a command line); it is not used by `make handoff`.

What does not travel: uncommitted changes (commit them), ignored files,
transcripts of the local session, terminals, and Claude configuration, skills or
MCP servers of the Mac. Put what the agent needs in the briefing and the
repository. The briefing is not secret-safe, so do not put secrets in it. It
appears as base64 in the argument list of `aws ssm send-command` on the Mac and
of the root processes on the host (visible in `/proc` to local users while they
run), as plain text in the argument list of `paseo run` inside the host (Paseo
0.22.3 takes the prompt as an argument), and in the SSM command history for
anyone with `ssm:ListCommands`. Only the hand-off between the root stage and
the agent-user stage goes through stdin. The limit for command parameters was not measured against AWS; if AWS
rejects a large briefing the CLI shows only the error class.

### Shutdown and cost

A running agent keeps the host on. An agent waiting for input or permission
does not count as activity: without a hold the host stops 30 minutes after it
goes idle. The default 4-hour hold plus the idle window means a handoff costs
about 4.5 hours of the instance, and the hold replaces any earlier one. The
`max_uptime_hours` limit still applies; for longer jobs use `make pin ARGS=on`
(continuous cost; run `make pin ARGS=off` afterwards). If a handoff fails after
the hold, the CLI says so: run `make down` if you will not retry.

### Deployment

The helper is part of the host bundle. After merging, an explicitly authorized
deployment must apply the bundle change and then run `make provision`
(`make hold ARGS=1h` first avoids a shutdown in between). Until then
`make handoff` reports that the update is pending after the capability check and
creates nothing.

### Way back (host to Mac)

1. In the app on the host side, ask the agent to commit and `git push` the
   branch, and stop or archive it. Alternatively `make ssh`, `sudo -iu agent`,
   go to the worktree and run `git status` / `git push` yourself.
2. On the Mac: `git fetch origin`, `git switch <branch>`,
   `git merge --ff-only origin/<branch>`. If it is not a fast-forward, integrate
   by hand; never force-push.
3. Optional: create a workspace on the branch in the local app and start a new
   agent with a briefing.
4. If you will not use the host again: `make down`.

## Agents pipeline and openspec

What is installed:

- `openspec` (`@fission-ai/openspec`, pinned as `OPENSPEC_VERSION` in
  `host/versions.env`) as a root-owned global CLI at `/usr/bin/openspec`, like
  the other agent CLIs: it is in `agent_clis` and `make setup` offers to repair
  it. It is installed with `--ignore-scripts`. Its telemetry is not disabled by
  this repo (follow-up: set `OPENSPEC_TELEMETRY=0` in the runtime unit).
- Optionally, an agents pipeline: a GitHub repository with `bin/bootstrap.sh`
  that installs its releases under a directory of `agent`'s home on the
  encrypted persistent volume. Disabled by default; this repository names no
  pipeline. The directory name and the two variables passed to bootstrap
  (`PIPELINE_HOME_DIRNAME`, `PIPELINE_ENV_HOME`, `PIPELINE_ENV_REMOTE` in
  `host/core/lib/pipeline.sh`) are that pipeline's interface (its runtime and
  consumer stubs resolve the same directory), so they are not configurable
  here: moving the directory would orphan an existing install. The active
  release follows the pipeline's own `v*` tags.

Configure (outside the repository): set the Terraform variable
`agents_pipeline_repo` to `OWNER/REPO` without committing it:

- `envs/prod/local.auto.tfvars` with `agents_pipeline_repo = "<OWNER>/<REPO>"`
  (gitignored through `*.tfvars`; check with
  `git check-ignore -v envs/prod/local.auto.tfvars`), or
- `export TF_VAR_agents_pipeline_repo='<OWNER>/<REPO>'` before
  `terraform plan` / `make plan`.

Terraform then manages the non-secret String parameter
`/agent-host/config/agents_pipeline_repo`; it does not exist while the variable
is empty (SSM rejects empty values). `make provision` validates it and appends
`AGENTS_PIPELINE_REPO=<OWNER>/<REPO>` to `/etc/agent-host/versions.env`; the
committed `host/versions.env` keeps it empty. Without the parameter, provision
and `make setup` report the pipeline as not configured (exit 3, summary
`deshabilitado`) and never fail. An invalid value is logged and treated as not
configured.

Existing install (upgrading from a bundle that named the repository): set
`agents_pipeline_repo` to the same `OWNER/REPO` as the current origin before the
next plan. The plan adds that parameter and publishes the new bundle (the bundle
object is replaced create-before-destroy, as on every bundle change; the
instance and user_data do not change). After `make provision` the refresh works
as before on the same directory. Left empty, the installed copy stays untouched
and keeps updating itself on session start; only the provision/`make setup`
refresh stops. An origin with a former owner name is no longer accepted: it is
kept and reported for manual review; set it to
`https://github.com/<OWNER>/<REPO>.git` by hand.

When: `make provision` refreshes it as `agent` when `gh` is already
authenticated (a recreated instance on an existing volume needs no manual
step); otherwise it is skipped with an info line. On a new volume the
"Pipeline de agentes y openspec" step of `make setup` installs it right after
the GitHub login. The pipeline also updates itself on session start.

Never over SSH: the clone uses `gh repo clone` (HTTPS, the personal `gh`
session of `agent`; the SSM `gh_token` secret is not used). While the refresh
runs, Git has `GIT_ALLOW_PROTOCOL=https`, `GIT_SSH_COMMAND=/bin/false`,
`insteadOf` rewrites from `git@github.com:`/`ssh://` to HTTPS and no hooks, all
through process environment variables; `~/.gitconfig` is not touched. An
`origin` that is the SSH form of the configured repository is normalised to
`https://github.com/<OWNER>/<REPO>.git`; any other origin (other owner, fork,
mirror, credentials or query in the URL) is kept and reported for manual review. The refresh runs only as `agent`, with a clean
environment and timeouts, uses `git pull --ff-only` (never reset, stash or
clean) and skips when the home volume is not mounted.

Verify (human, on the host after an authorized deployment):

```sh
runuser -u agent -- bash -lc 'command -v openspec && openspec --version'
grep '^AGENTS_PIPELINE_REPO=' /etc/agent-host/versions.env
runuser -u agent -- bash -c '. /opt/agent-host/core/lib/pipeline.sh; d=$HOME/$PIPELINE_HOME_DIRNAME; v=$(node "$d/current/bin/agents-pipeline.mjs" version); [ "$v" = "$(cat "$d/current/VERSION")" ] && echo "ok $v"'
runuser -u agent -- bash -c '. /opt/agent-host/core/lib/pipeline.sh; git -C "$HOME/$PIPELINE_HOME_DIRNAME/repo" remote get-url origin'
```

`agents-pipeline brief pipeline` only works inside a consumer repository
(outside one it exits 2 with `BLOCKED — not inside a git repository`, and
inside one it needs `.claude/pipeline/config.json` and writes `.claude/pipeline/.brief/`),
so the install verifies with `agents-pipeline version` against `current/VERSION`.
Run `brief pipeline` from a consumer repo clone when you want that check.

Timeouts: the internal steps (auth check 20 s, clone 240 s or pull 60 s,
bootstrap 240 s, verification 20 s) add up to less than the 600 s outer limit.
Long commands run through `timeout`, and their refresh lock fd is closed for
their children. Ctrl-C in `make setup` reaches them and nothing is left holding
the lock. The outer 600 s limit of provision is not expected to fire, because
the inner budget stays below it. If it fires, `runuser` passes SIGTERM to
the top-level `--user` shell, which runs the refresh in its own process group and
forwards the signal there. The running step stops through its own `timeout -k 5s`;
the `--user` shell waits (at most 8 s, below the 10 s kill delay of provision)
until the whole group is gone, so the lock is released before it exits and the
next refresh runs normally. Short Git commands (`config`, `remote set-url`,
`status`) still inherit the fd for milliseconds.
Exit code 3 means skipped; the reason (not configured, home not mounted, node/git/gh
missing, gh not authenticated, refresh in progress) is logged just before it.

Freeze or disable: set `pin_version` in `config.json` of the pipeline directory
(`~/$PIPELINE_HOME_DIRNAME/config.json`; this repo never writes it) to freeze the
release. To disable the preinstall, empty or remove `agents_pipeline_repo` and
apply: the plan deletes the SSM parameter, which needs human approval per
CLAUDE.md; then run `make provision`. The installed copy is not deleted.

Trade-off: `bootstrap.sh` runs from the tip of the configured pipeline repository as
`agent`, so whoever can write to it can run code as `agent` on the host. That
code already runs in every Claude session, so preinstalling it does not widen
the trust boundary. Not applied: a global `url.https://github.com/.insteadOf`
for `agent`; add it manually if you want other repos to avoid SSH too.

## Interactive personal setup

After an explicitly authorized deployment/provisioning has installed the updated
bundle, run from a real terminal on the workstation (replace `<profile>` with
your AWS CLI profile):

```sh
AWS_PROFILE=<profile> make setup
# equivalent: AWS_PROFILE=<profile> ./bin/agent-host setup
```

This preserves the selected profile, starts the host if needed, waits for SSM
and runtime health, and opens an interactive SSM command. A missing setup
entrypoint reports **update pending**; setup does not upload a local script,
publish a bundle, deploy, restart services or copy workstation credentials.
Do not put personal answers in `ARGS`, environment files or Run Command.
All three terminal descriptors must be TTYs. Local requirements are AWS CLI,
Session Manager plugin, jq, cached INSTANCE_ID and the existing start/SSM
permissions, plus `ssm:GetDocument` for `AWS-StartInteractiveCommand` and
`SSM-SessionManagerRunShell`. AccessDenied requires a deliberate operator policy
review; setup does not grant itself permissions.

Before personal input, setup verifies the known AWS interactive document and
Session Manager preferences, then checks the running host agent, its installed
configuration template and the effective-on-start configuration. The known
absence of preferences (`InvalidDocument`, recognized in the legacy format and
with the AWS CLI v2 `aws: [ERROR]: ` prefix, only with CLI exit status 254 and
on the first line of the error) and defaults without recording are supported.
When setup stops it prints only the error class (AWS code or `unknown error, CLI
exit N`), never AWS text. `AccessDeniedException` needs a deliberate policy
review; `ExpiredTokenException`, `UnrecognizedClientException` and
`InvalidClientTokenId` need refreshed credentials for the profile; `unknown`
points to network or local CLI configuration. S3/CloudWatch destinations, recording shell profiles, disk session
logs, custom agent arguments, unreadable/unknown configuration, or configuration
modified after agent startup stop setup. It does not change logging globally
and has no bypass flag. Resolve such policy requirements deliberately with the
operator before retrying. This check is conservative: a future document/agent
schema may need a reviewed compatibility update. Other organizational or
third-party terminal recording is outside these checks.

The supervisor requires agent's existing `/home/agent` mount to match the
provisioned UUID, ext4 label and owner. No fallback home, mount/format operation
or recursive ownership change occurs. It offers explicit root-level repair of
Git and the existing versioned CLI installers (including `openspec`). Skipping/unavailable pins are
pending, never an implicit downgrade. Git uses the Ubuntu 24.04 archive pin
from `host/versions.env`, with matching git-man, as a floor within one upstream:
an installed revision with the same epoch and upstream and an equal or newer
Ubuntu revision is accepted (setup prints "revisión X aceptada"), installs pick
the highest such revision offered by Ubuntu, and another upstream or an older
revision needs explicit action, never a downgrade; retired pins must be
refreshed in a reviewed bundle. Installers never authenticate.

Personal steps run with uid/gid `agent`, cwd/HOME `/home/agent`, umask 077 and a
clean environment, without API keys, AWS variables, BASH_ENV or login profiles:

1. Configure Git name/email, conserving existing values by default. Replacement
   needs an explicit `r`; control characters are rejected. Both `~/.gitconfig`
   and the XDG global file (`~/.config/git/config` by default), including all
   ancestors, are checked before identity reads/writes and GitHub helper setup.
   Symlinks or overrides outside HOME leave the step pending without following
   them. An existing regular XDG configuration stays in place and retains
   unrelated keys; setup does not force migration to `~/.gitconfig`.
2. Install pinned nvm (the commit that `v0.42.0` peels to, verified with
   `HEAD^{commit}`) and project Node under `~/.nvm`. Foreign/modified nvm,
   profile symlinks, and an npmrc `prefix`/`globalconfig` are left for inspection.
   Managed Bash blocks use `--no-use`; existing content/default aliases remain.
   Use `nvm use 22.16.0`, or a project's `.nvmrc`, in your project shell. The
   assistant uses a subshell for nvm; system Node/global CLIs and systemd PATH
   retain their original environment.
3. GitHub: approve `gh auth login --hostname github.com --git-protocol https
   --web` using the link/code on your local browser. After success, configure
   the credential helper for github.com only. No SSH keys or PAT prompt.
4. Codex: approve device code using your ChatGPT subscription. Enable device
   login in account/workspace settings first if required. If policy blocks it,
   retry after the human change or skip; setup does not fall back to API keys.
5. Claude: approve `claude auth login --claudeai` with your subscription. On a
   headless host, open its URL locally and complete the manual code flow in the
   terminal. No Console billing, `setup-token` or inference is used.
6. Agents pipeline and openspec: installs or refreshes
   the pipeline directory (`~/$PIPELINE_HOME_DIRNAME`) with the same gh session
   when `agents_pipeline_repo` is configured (see
   [Agents pipeline and openspec](#agents-pipeline-and-openspec)); otherwise it
   reports not configured. It stays
   pending until step 3 succeeds and can be retried.
7. Optionally clone `OWNER/REPO` or `https://github.com/OWNER/REPO[.git]` into
   `~/worktrees/<owner>/<repo>`. Existing destinations and failed partial clones
   are preserved; inspect partial directories yourself before retrying. Symlink
   escapes, credentials in URLs, SSH, other hosts/protocols and shell payloads
   are rejected. Cloning ignores URL rewrites/templates/hooks from global Git
   configuration, uses a fixed gh HTTPS helper, disables redirects, and never
   executes a project or initializes submodules.

Each step supports execute/retry, skip (the default) or quit. Valid sessions are
checked again and preserved; an existing API/other authentication method is
reported pending instead of being replaced/logout. Unrecognized CLI versions and
Claude managed settings that could override diagnostic routing remain pending
for a reviewed compatibility check before inspecting/login to that provider. The final status is based
on the CLIs, without dumping raw account/token data. A conflict detected in the
service's materialized API/provider variables remains pending: setup neither
removes those variables nor claims that systemd has switched to subscriptions.
Review the service environment separately before assuming subscription usage.

Run the same `make setup` to resume. Successful prior changes remain; there is
no authoritative “login complete” marker. CLI return codes are 0 complete,
2 completed with pending/skipped steps or deadline, 1 preflight/session failure,
and 130 interruption/quit/EOF. `make` itself normally wraps a failing recipe as
exit 2; use `./bin/agent-host setup` when scripting return-code handling.
Root tool-preparation quit/EOF also means 130; its deadline means 2.

The SSM shell plugin's transport return code does not report the remote command's
exit. Setup therefore requires bundle **result protocol v2** and generates a new
internal 32-character lowercase hexadecimal request id per execution. The only
variable shell word passed to SSM is that validated id, serialized with jq; no
personal input is included. The supervisor publishes only a protocol tag, id and
code 0/1/2/130 in a private root-owned directory under the `/run` tmpfs, after
cleaning its process group, diagnostics and own hold. A separate fixed Run
Command query reads and consumes that execution's record. Terminal/login output
continues directly through the TTY; it is never captured or parsed for status.

A successful transport without a matching valid final record is **unconfirmed**
and exits 1. Corrupt/missing/stale state, another request's record and read or
publication failures cannot report success. Local interruption remains 130 even
if the plugin exits 0; other transport failures exit 1. A disconnected/killed
supervisor may publish no record, so do not infer completion from session close;
re-run setup to inspect actual installations and sessions. Its existing maximum
lease/deadline still applies and no reader creates/renews a hold. Uncollected
state contains only non-sensitive epoch/id/enum metadata: validity is bounded to
70 minutes, stale owned records are removed on the next setup, and `/run` clears
on reboot. Invalid metadata requires root inspection/reboot if automatic cleanup
cannot establish its ownership/age. This channel adds no AWS/IAM resources.

OAuth caches and identity live under `/home/agent`, persist across stops, and
can be included in the existing encrypted snapshots. On Linux without a
keyring gh may use its normal private file cache. Revoke sessions through each
provider and manage snapshot retention when decommissioning. Codex login logs
(`log_dir`) and Claude debug logs are directed to a private per-run tmpfs
folder; the supervisor removes only its own diagnostics on exit. Normal OAuth
caches persist. Links/codes appear directly in the interactive terminal, never
Run Command, Terraform, summaries or issue/PR evidence. Do not record that
terminal or paste login output into support artifacts. A hard kill can leave
tmpfs diagnostics until reboot or a deliberate root cleanup; provider-side and
other third-party logs are governed separately.

A root-owned, independent lease in `/run/agent-host/setup-holds` suppresses idle
shutdown for **at most 60 minutes from that execution's start**. The personal
process also has that deadline; there is no automatic renewal. EXIT/HUP/INT/TERM
clean only the current lease and diagnostics, conserving operator hold/pin and
other leases. After SIGKILL/disconnection that prevents cleanup, the lease
expires by itself and `/run` clears at reboot. Pin retains precedence over max
uptime; max uptime still wins over setup. A pre-existing pin can therefore keep
the VM on after setup: it is never disabled automatically.

Leaving setup releases its hold without stopping the VM. While the lease lives
it refreshes the idle counter at each tick, so after setup ends the host keeps
a full `idle_minutes` window with the T-5 warning.
Use `make status` and, deliberately, `make down`. Incremental setup compute is
up to roughly one hour per execution at configured HOURLY_PRICE, plus watcher
cadence/startup and download/storage costs. Repeated executions, active agents
or a pin can extend total use; this is not an account spending cap. EBS and
snapshots continue billing when stopped. No resources, IAM, ingress, NAT or EIP
are added by setup.

Human acceptance after an authorized deployment remains pending: verify real
SSM preferences/agent compatibility, uid/TTY/HOME/UUID, each browser login and
service conflicts, re-run without credential/repository loss, select another
project Node without changing runtime health, cancel/disconnect and observe
lease expiry/idle shutdown and persistence after wake. Local mocks establish
none of the account, device-policy, provider eligibility or AWS timing facts.

References for pinned behavior: [SSM agent template](https://github.com/aws/amazon-ssm-agent/blob/mainline/amazon-ssm-agent.json.template),
[SSM logging](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-logging.html),
[Codex login](https://learn.chatgpt.com/docs/auth),
[Codex 0.173.0 login logging](https://github.com/openai/codex/blob/rust-v0.173.0/codex-rs/cli/src/login.rs),
[Claude auth](https://code.claude.com/docs/en/authentication),
[Claude debug directory](https://code.claude.com/docs/en/env-vars),
[gh login](https://cli.github.com/manual/gh_auth_login),
[nvm v0.42.0](https://github.com/nvm-sh/nvm/tree/v0.42.0),
[Ubuntu Git amd64](https://packages.ubuntu.com/noble-updates/amd64/git) and
[arm64](https://packages.ubuntu.com/noble-updates/arm64/git).
