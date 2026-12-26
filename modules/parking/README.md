# modules/parking

Step Function that parks the host volumes when the instance stops and restores
them when it starts again (volume parking 2/6, #60, part of #58). The module
only exists with `enable_volume_parking = true` (`count = 0` otherwise, so the
flag-off plan has no changes). Nothing starts or stops it from the CLI, the
remote start Lambda or the control app yet (#61); retention of the cycle
snapshots, the DLM retirement and the cost table belong to #63, and turning the
flag on in prod to #64.

## What it creates

| Resource | Purpose |
| --- | --- |
| `aws_sfn_state_machine.parking` | Standard workflow `${name}-parking` with `park`, `seed`, `restore` and `reconcile` branches (`state_machine.asl.json`) |
| `aws_lambda_function.ops` | Decisions, pollers, state, lock and `DataState` (`lambda/parking/ops.py`) |
| `aws_lambda_function.guard` | The only code that can delete a volume (`lambda/parking/guard.py`), concurrency 1 |
| `aws_dynamodb_table.parking` | Lock, state, per-cycle record and duration history (on-demand, CMK, PITR, deletion protection) |
| `aws_cloudwatch_event_rule.stopped` / `.reconcile` | `stopped` event of the host starts `park`; a daily schedule starts `reconcile` |
| `aws_rbin_rule.cycle_snapshots` | Keeps deleted cycle snapshots 7 days by tag |
| four IAM roles | Step Function, ops, guard and EventBridge, each least privilege |

## How a volume is deleted

The state machine has no delete state and its role has no delete permission.
After the root and data volumes are detached (root first) and both snapshots
are `completed`, `ParkGuard` invokes the guard Lambda once per volume with only
`op`, `cycle_id`, `role` and its own execution id. The guard rereads everything
from AWS and DynamoDB and deletes only if all of this holds, twice (with the
lock taken conditionally in between):

- the snapshot is `completed` at 100%, of the same volume, recorded for this cycle, newer than the
  stop reference, encrypted with the project CMK and tagged for this project, instance, role and cycle;
- the volume is `available`, detached, tagged for this project, instance and role, and the same size as the snapshot;
- the instance is `stopped` and was not launched after the stop reference;
- the lock still belongs to this execution and this cycle.

Any failure leaves the volumes in place and publishes an SNS alert; the daily
reconcile retries. `tests/parking/guard_static_check.py` proves by AST that
there is exactly one `delete_volume` call, after both checks, and
`tests/static/volume-parking-sfn.bats` that only `iam_guard.tf` grants
`ec2:DeleteVolume`. A restore from snapshots only uses snapshots the guard
marked `AgentHostVerified`; the ops role is limited to those by IAM too.

## Execution contract (v1)

Input (unknown keys are rejected with `invalid_input`):

```json
{"action": "restore", "requested_by": "cli|remote_start|control_app|schedule|manual", "start": true, "volume_initialization_rate_mibps": 0}
{"action": "park", "trigger": "ec2-stopped|manual", "mode": "park|seed", "event_id": "<id>", "event_time": "<ISO>"}
{"action": "reconcile", "trigger": "schedule|manual"}
```

`start = false` restores and attaches without starting the instance. The
initialization rate is 0 (off) or 100-300 MiB/s and is passed to every
`CreateVolume`. Recommended execution name for starters:
`restore-<requested_by>-<YYYYMMDDTHHMMSSZ>`.

Output of a successful execution (a failed one ends `FAILED` with error
`VolumeParkingFailed`; the detail is in `DataState` and the SNS alert):

```json
{"schema": 1, "action": "restore",
 "outcome": "started|attached|parked|seeded|noop|aborted|already_running|already_in_progress|busy|disabled",
 "cycle_id": "r-20261226T100000Z-1a2b3c", "instance_id": "i-0123456789abcdef0",
 "volumes": {"root": {"volume_id": "vol-...", "source": "snapshot|live|attached", "snapshot_id": "snap-...", "size_gb": 30}},
 "phase_durations_s": {"restore:creating": 12}, "volume_initialization_rate_mibps": 0,
 "owner_execution": "only with already_in_progress"}
```

Starters need `states:StartExecution` on `state_machine_arn` and
`states:DescribeExecution` on `execution:${name}-parking:*`. With
`already_in_progress`, follow `owner_execution`.

### `DataState` tag

The instance tag `DataState` (key output `data_state_tag_key`) reports the phase:

```
v=1 phase=<phase> progress=<0-100> since=<ISO8601Z> updated=<ISO8601Z> cycle=<cycle_id>[ at=<phase>][ err=<code>]
```

Phases: `restore:waiting|creating|attaching|starting`, `park:detaching|snapshotting|verifying`,
`seed:snapshotting|verifying`, `reconcile:inspecting`, and the terminal `parked`,
`seeded`, `started`, `attached`, `aborted`, `failed` (`at` and `err` only on `failed`).
No tag means `legacy` (flag off, or before the seed). `progress` is the size-weighted
snapshot progress during `*:snapshotting`. The value is at most 256 characters of
`[A-Za-z0-9 +\-=._:/@]`. `parse_data_state` in `lambda/parking/parking_core.py` is
tolerant (`{}` for anything that is not `v=1`) and can be copied by readers.
The DynamoDB table also keeps `state/current` and, per action, `history#<action>`
items with phase durations (newest first with `ScanIndexForward = false`) for an ETA.

## Concurrency

One lock item (`pk=lock`) with conditional writes serializes executions. A restore
that finds a park running sets `preempt_requested`; the park aborts at its next poll,
before it verifies, and the restore reattaches the live volumes. Once a park reaches
`park:verifying` it cannot be aborted, so the restore waits. A second restore reports
`already_in_progress`. A lock whose owner is no longer running is taken over and
notified. Park and reconcile report `busy` when anything runs.

## Kill switches

1. `enable_volume_parking = false`: the module does not exist.
2. `triggers_enabled = false`: both EventBridge rules are `DISABLED`.
3. Without Terraform: set the SSM parameter `/agent-host/config/volume_parking` to anything
   other than `enabled`. Park, seed and reconcile finish as `disabled`; restore keeps
   working because recovering is always safe. The next apply restores the value.

## Seed (procedure for #64)

Once the flag is on and the instance is **stopped**:

1. Tag the live volumes (a human step; the roles cannot do it). Use the real ids, never commit them:

   ```sh
   aws ec2 create-tags --resources <root-volume-id> --tags \
     Key=Project,Value=agent-host Key=AgentHostInstance,Value=<instance-id> \
     Key=AgentHostRole,Value=root Key=Name,Value=agent-host-root
   aws ec2 create-tags --resources <data-volume-id> --tags \
     Key=Project,Value=agent-host Key=AgentHostInstance,Value=<instance-id> \
     Key=AgentHostRole,Value=data Key=Name,Value=agent-host-data
   ```

2. Seed without deleting:
   `aws stepfunctions start-execution --state-machine-arn "$(terraform -chdir=envs/prod output -raw volume_parking_state_machine_arn)" --name seed-<ts> --input '{"action":"park","mode":"seed","trigger":"manual"}'`.
   Expect `outcome=seeded`, two snapshots tagged `AgentHostVerified`, the volumes still attached and `DataState phase=seeded`.
3. First real park: input `{"action":"park","trigger":"manual"}` (incremental over the seed).
4. Restore: `{"action":"restore","requested_by":"manual"}`, or through #61.

Activating the flag with untagged volumes makes the first stop fail with `missing_tags`:
the alert arrives and the volumes stay. Tag them and run a manual `reconcile`.
Optional human check before #64, with the deployment credentials: `aws stepfunctions
validate-state-machine-definition` on the rendered definition.

## Disabling after activation

The table has `prevent_destroy` and deletion protection, and the Recycle Bin rule has
`prevent_destroy`, so setting the flag back to `false` fails the plan on purpose. Turning
parking off after it ran is a manual procedure (restore the volumes first, then remove the
protections); the runbook is part of #63. Do not change the state machine mid-execution.

## Recycle Bin and its lock

`aws_rbin_rule.cycle_snapshots` retains snapshots tagged `AgentHostParking=cycle` for
`snapshot_recycle_bin_days` (7) after deletion. AWS documents that Recycle Bin can lock
only Region-level retention rules ("You can't lock tag-level retention rules"), and a
Region-level rule would retain every snapshot of the account and Region, so the rule is
intentionally **unlocked** and no lock variable exists. The owner may decide to add a
locked Region-level rule separately (cost and blast radius reach other projects).

## Costs

No fixed cost: everything is billed per use. A park is about 100 state transitions, a restore
about 60 and the daily reconcile about 12 (the free tier covers 4000 a month); Lambdas and the
on-demand table add well under one cent a month. Snapshots (the first one is full, the rest
incremental) and restored volumes are the real cost; the complete table is part of #63.
A restore that fails can leave volumes alive until the next reconcile (at most a day).

## IAM blast radius

- Step Function role: detach/attach only tagged volumes of this host in its zone, snapshot them with
  fixed tags, start this instance, invoke the two functions, publish alerts. No delete.
- ops role: create gp3 encrypted volumes in the host zone, up to the cycle sizes, only from verified
  snapshots, with fixed tags; write the instance `DataState` tag only; read its table and three SSM
  String parameters; describe its own executions. No delete, no secrets.
- guard role: the only `ec2:DeleteVolume`, limited by project, instance and role tags and the zone;
  may only add `AgentHostVerified` to snapshots.
- events role: `states:StartExecution` on this state machine.
- KMS statements always carry `kms:ViaService`; `CreateGrant` also requires `kms:GrantIsForAWSResource`.
- Describe calls on `*` expose metadata in read mode, as `remote_start` and `control_app` already do.

## Known limits

- An SDK `CreateSnapshot` retry after a timeout can leave an extra unreferenced snapshot; because
  it is never verified, a later restore stops with `newer_unverified_snapshot` instead of guessing.
- The state machine has no execution logging (Standard keeps 90 days of history and every failure
  alerts through SNS); this avoids log delivery permissions on `*`.
- If `CreateVolume` is denied on `ec2:ParentSnapshot` or `ec2:VolumeType` during the first real
  restore (#64), drop only that condition and record it in that PR.

## Tests

`tests/parking/` has the Python tests (`python3 -m unittest discover -s tests/parking -p '*_test.py' -t .`),
the ASL linter and the local interpreter of the state machine; `tests/parking.tftest.hcl` (in this directory) is the
mocked-provider `terraform test`; `tests/static/volume-parking-sfn.bats` has the static guards.
