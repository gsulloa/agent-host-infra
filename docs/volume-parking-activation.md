# Volume parking activation (#64, human)

This runbook turns volume parking on for an existing deployment with live volumes
(prod: root 30 GiB, data 30 GiB) and runs the first park and restore cycle with a
100 GiB data volume. Only the owner runs it: every `terraform apply` and every
`aws` command below is a human action with the authorized profile, after reading
the plan. Agents only prepare and review. How the cycle works, the error codes,
the kill switch and the manual recovery are in
[operations.md](operations.md#volume-parking-58); costs in the
[README](../README.md#estimated-cost).

Every step has guards that print `...-OK` or `STOP`. On `STOP`, do not continue:
read the error, use [Rollback](#7-rollback-by-step) and ask in the issue.
Never paste account ids, ARNs, volume or snapshot ids, emails or URLs in issues or
PRs.

## Overview

| Step | What | Host | Reversible |
| --- | --- | --- | --- |
| 0 | Shell setup | any | read-only |
| 1 | Pre-checks, including a rehearsal plan and the state machine validation | any | read-only |
| 2 | Apply 1: pending `main` changes with the flag off, `make provision` | running, then stopped | yes |
| 3 | Apply 2: activation with the triggers off | stopped | **IRREVERSIBLE in Terraform** (forgets `data_v2`, creates the protected table and Recycle Bin rule); the host keeps working on live volumes |
| 4 | Seed: tag the live volumes, verified snapshots without deleting anything | stopped | yes |
| 5 | First start through the state machine (live volumes), Apply 3: triggers on | running | yes |
| 6 | First and second park and restore cycles, phone checklist | stopped, running | **IRREVERSIBLE** (the first park deletes the live volumes; the data stays in verified snapshots) |
| 7 | Rollback by step | | |
| 8 | Cleanup after the validation window, measured cost | stopped | **IRREVERSIBLE** (deleting DLM snapshots) |

The state machine exists only with `enable_volume_parking = true`, and the flag can
only turn on together with the `removed` blocks of `data_v2`. So the flag turns on
first with both EventBridge rules disabled (`-var=volume_parking_triggers_enabled=false`).
Then the seed runs by hand, and only after a start through the state machine are the
triggers turned on.

## 0. Shell setup

Run this in every new terminal, from the repository root. `envs/prod/backend.hcl` and
`envs/prod/local.auto.tfvars` stay in place across `git switch` because they are
gitignored.

```sh
export AWS_PROFILE=<profile> AWS_REGION=us-east-1
export TF_VAR_alert_email='<email>'   # or alert_email in envs/prod/local.auto.tfvars
tfp() { terraform -chdir=envs/prod "$@"; }
WORK=$(mktemp -d) && echo "work dir: $WORK"   # plans and rendered files; removed in step 8
aws sts get-caller-identity --query Arn --output text   # the authorized identity; do not paste it anywhere
tfp init -backend-config=backend.hcl -input=false >/dev/null && echo INIT-OK
INSTANCE_ID=$(tfp output -raw instance_id) && echo "$INSTANCE_ID"
KMS_ARN=$(aws kms describe-key --key-id alias/agent-host --query KeyMetadata.Arn --output text)
ds() { aws ec2 describe-tags --filters "Name=resource-id,Values=$INSTANCE_ID" Name=key,Values=DataState --query 'Tags[0].Value' --output text; }
attached() { aws ec2 describe-volumes --filters "Name=attachment.instance-id,Values=$INSTANCE_ID" --output json; }
vols() { aws ec2 describe-volumes --filters "Name=tag:AgentHostInstance,Values=$INSTANCE_ID" --query 'Volumes[].[VolumeId,State,Size,Attachments[0].Device,Tags[?Key==`AgentHostRole`]|[0].Value]' --output table; }
wait_exec() {
  while :; do
    s=$(aws stepfunctions describe-execution --execution-arn "$1" --query status --output text)
    printf '%s %s %s\n' "$(date -u +%H:%M:%S)" "$s" "$(ds)"
    [ "$s" = RUNNING ] || break
    sleep 15
  done
}
exec_secs() {
  aws stepfunctions describe-execution --execution-arn "$1" --output json |
    python3 -I -c 'import json, sys, datetime as d; e = json.load(sys.stdin); f = d.datetime.fromisoformat; print(int((f(e["stopDate"]) - f(e["startDate"])).total_seconds()), "s")'
}
```

After step 3 also set `SM_ARN=$(tfp output -raw volume_parking_state_machine_arn)`.

## 1. Pre-checks (read-only)

1.1 Tools: `terraform version` (1.11 or newer, as pinned in `.terraform-version`),
`aws --version` (`aws-cli/2`), `jq --version`, `session-manager-plugin --version`,
`python3 --version`.

1.2 Checkout: `git status --short` prints nothing and `git log -1 --oneline` is the
commit you mean to deploy.

1.3 The instance and its volumes:

```sh
aws ec2 describe-instances --instance-ids "$INSTANCE_ID" --query 'Reservations[0].Instances[0].[State.Name,RootDeviceName,Placement.AvailabilityZone,InstanceType]' --output text
attached | jq -r '.Volumes[] | [.VolumeId, .Attachments[0].Device, .Size, .VolumeType, .Encrypted] | @tsv'
attached | jq -e --arg k "$KMS_ARN" '[.Volumes[] | {d: .Attachments[0].Device, ok: (.Encrypted and .KmsKeyId == $k and .VolumeType == "gp3")}] | length == 2 and ((map(.d) | sort) == ["/dev/sda1", "/dev/sdg"]) and all(.ok)' >/dev/null && echo PRECHECK-VOLUMES-OK || echo 'STOP: expected exactly root /dev/sda1 and data /dev/sdg, gp3, encrypted with alias/agent-host'
```

Expected: `stopped` or `running`, `/dev/sda1`, the zone, `m7g.large`; two volumes of 30 GiB;
`PRECHECK-VOLUMES-OK`. A volume on `/dev/sdf` (the pre-#53 data volume) is a `STOP`: the
state machine rejects any other device (`unexpected_volumes`); retire it first
([Shrink the data volume](operations.md#shrink-the-data-volume-53-human)).

1.4 Nothing is left from an earlier attempt:

```sh
aws stepfunctions list-state-machines --query "stateMachines[?name=='agent-host-parking'].name" --output text   # empty
aws ssm get-parameters --names /agent-host/config/volume_parking /agent-host/config/parking_state_machine_arn --query 'length(InvalidParameters)'   # 2 (both absent)
aws ec2 describe-snapshots --owner-ids self --filters Name=tag:AgentHostParking,Values=cycle --query 'length(Snapshots)'   # 0
aws ec2 describe-volumes --filters Name=status,Values=available Name=tag:Project,Values=agent-host --query 'length(Volumes)'   # 0
```

1.5 Inventory for step 8 (write the count down, not the ids):

```sh
aws ec2 describe-snapshots --owner-ids self --filters Name=tag:Snapshot,Values=daily --query 'Snapshots[].[StartTime,VolumeSize,State]' --output table
```

1.6 Alerts reach you (the ready email and every failure):

```sh
aws sns list-subscriptions-by-topic --topic-arn "$(tfp output -raw alerts_topic_arn)" --query 'Subscriptions[].[Protocol,SubscriptionArn]' --output text
```

Expected: `email` with a subscription ARN, not `PendingConfirmation`.

1.7 Informative: `aws rbin list-rules --resource-type EBS_SNAPSHOT --output table`
(existing Recycle Bin rules).

1.8 Optional cost baseline before the migration: run the command of
[8.5](#8-cleanup-and-measured-cost) for the last 14 days and note the cost of the days
the host was stopped all day. Each Cost Explorer request costs 0.01 USD.

1.9 Rehearsal of the activation plan and validation of the rendered state machine.
This is read-only: **never apply this plan**. Use the reviewed PR head before the merge,
or `origin/main` after it.

```sh
git fetch origin && git switch --detach origin/main   # or the PR head for a rehearsal before the merge
tfp init -backend-config=backend.hcl -input=false >/dev/null
tfp plan -input=false -var=volume_parking_triggers_enabled=false -out="$WORK/rehearsal.tfplan"
tfp show -json "$WORK/rehearsal.tfplan" | scripts/plan-guard.sh apply2
tfp show -json "$WORK/rehearsal.tfplan" | jq -r '.resource_changes[] | select(.address == "module.parking[0].aws_sfn_state_machine.parking") | .change.after.definition' >"$WORK/asl.json"
jq -e '.StartAt and (.States | length > 0)' "$WORK/asl.json" >/dev/null && echo ASL-RENDERED || echo 'STOP: definition not found in the plan'
aws stepfunctions validate-state-machine-definition --type STANDARD --definition "file://$WORK/asl.json" --query '[result, length(diagnostics)]' --output text
aws stepfunctions validate-state-machine-definition --type STANDARD --severity WARNING --definition "file://$WORK/asl.json" --query 'diagnostics[].[severity,code,location,message]' --output table
rm -f "$WORK/rehearsal.tfplan"
```

Expected:

- `PLAN-GUARD apply2: OK (...)`. Before Apply 1 the plan may also show the bundle
  replacement and the forget without `[0]`; both are accepted.
- `ASL-RENDERED`, then `OK 0`.
- Warnings (an older CLI without `--severity` can skip that line) are written down in
  the issue and do not block. `FAIL` or any ERROR is a `STOP`.

## 2. Apply 1: pending changes with the flag off

Commit: `main` with #63 merged and #64 **not** merged. If #64 is already merged, skip to
[2-alt](#2-alt-64-already-merged).

```sh
git fetch origin && git switch main && git pull --ff-only
grep -Eq '^enable_volume_parking *= *false' envs/prod/terraform.tfvars && echo FLAG-OFF-OK || echo 'STOP: #64 is merged, use 2-alt'
tfp init -backend-config=backend.hcl -input=false >/dev/null
tfp plan -input=false -out="$WORK/apply1.tfplan"
tfp show -json "$WORK/apply1.tfplan" | jq -r '.resource_changes[] | select(.change.actions != ["no-op"] or .previous_address) | "\(.change.actions | join(",")) \(.address)\(if .previous_address then " <- \(.previous_address)" else "" end)"'
tfp show -json "$WORK/apply1.tfplan" | jq -e '[.resource_changes[] | select((.change.actions | index("delete") or index("forget")) and .address != "module.host.aws_s3_object.host_bundle")] | length == 0' >/dev/null && echo APPLY1-NO-DELETE-OK || echo STOP
tfp show -json "$WORK/apply1.tfplan" | jq -e '[.resource_changes[] | select(.address == "module.host.aws_instance.host" or (.address | test("data_v2|module\\.parking"))) | select(.change.actions != ["no-op"])] | length == 0' >/dev/null && echo APPLY1-INSTANCE-AND-VOLUMES-OK || echo STOP
```

Expected changes, and nothing else:

- `no-op module.host.aws_ebs_volume.data_v2[0] <- module.host.aws_ebs_volume.data_v2`
  and the same for the attachment (the #59 moves; absent if already applied);
- `create,delete module.host.aws_s3_object.host_bundle` (the only allowed replacement,
  create before destroy) and `update module.host.aws_ssm_parameter.bundle_key`;
- updates of the Lambda functions of `module.remote_start[0]` and `module.control_app[0]`
  (code), and possibly of the heartbeat stop Lambda;
- no change to `module.host.aws_instance.host`, nothing in `module.parking`, DLM unchanged.

```sh
tfp apply "$WORK/apply1.tfplan" && rm -f "$WORK/apply1.tfplan"
```

Expected: `Apply complete! Resources: 1 added, <n> changed, 1 destroyed.` (the old bundle object).

Then install the new units and leave markers to prove the data survives:

```sh
make up          # direct start (flag off): "... up in <N>s"; write N down as the live-volume baseline
make provision
make ssh
```

On the host:

```sh
systemctl is-enabled agent-host-data-grow.service agent-host-ready-notify.service   # enabled, enabled
systemctl show -p Result agent-host-data-grow.service                                # Result=success
df -h / /home/agent                                                                  # ~29G and ~29G
sudo -u agent sh -c 'date -u +%FT%TZ > /home/agent/.parking-marker-64'
date -u +%FT%TZ | sudo tee /var/lib/agent-host/parking-marker-64
cat /home/agent/.parking-marker-64 /var/lib/agent-host/parking-marker-64             # write both values down
exit
```

```sh
make down                                   # "stopped i-..."
attached | jq '.Volumes | length'           # 2: with the flag off nothing is parked
```

### 2-alt: #64 already merged

Skip Apply 1: Apply 2 (step 3) also carries the bundle and the Lambdas. After step 3,
tag the volumes (4.1), then run `make up` (it goes through the state machine and reuses
the live volumes), `make provision`, write the markers as above and run `make down`.
Only then continue with 4.2. The triggers are still off, so that stop parks nothing.

## 3. Apply 2: activation with the triggers off

**IRREVERSIBLE in Terraform:** this apply forgets `data_v2` (the state no longer manages
the live data volume) and creates the parking table and Recycle Bin rule, which have
`prevent_destroy`; setting the flag back to `false` afterwards fails on purpose. The host
keeps working on its live volumes until the first park (step 6).

Preconditions: #64 merged, the instance stopped, step 1.4 clean.

```sh
git fetch origin && git switch main && git pull --ff-only
grep -Eq '^enable_volume_parking *= *true' envs/prod/terraform.tfvars && grep -Eq '^data_volume_gb *= *100' envs/prod/terraform.tfvars && echo TFVARS-OK || echo STOP
[ "$(aws ec2 describe-instances --instance-ids "$INSTANCE_ID" --query 'Reservations[0].Instances[0].State.Name' --output text)" = stopped ] && echo STOPPED-OK || echo 'STOP: run make down first'
tfp init -backend-config=backend.hcl -input=false >/dev/null
tfp plan -input=false -var=volume_parking_triggers_enabled=false -out="$WORK/apply2.tfplan"
tfp show -json "$WORK/apply2.tfplan" | scripts/plan-guard.sh apply2
```

Expected plan: `Plan: 32 to add, 6 to change, 0 to destroy, 2 to forget.` (confirm the
counts recorded in the PR) and `PLAN-GUARD apply2: OK (...)`.

- Create:
  - `module.parking[0]` (23): `aws_sfn_state_machine.parking`;
    `aws_lambda_function.{ops,guard,retention}`; `aws_cloudwatch_log_group.{ops,guard,retention}`;
    `aws_iam_role.{sfn,ops,guard,retention,events}` and `aws_iam_role_policy.{sfn,ops,guard,retention,events}`;
    `aws_cloudwatch_event_rule.{stopped,reconcile}` (`state = "DISABLED"`) and their two targets;
    `aws_dynamodb_table.parking`; `aws_rbin_rule.cycle_snapshots`;
  - `aws_ssm_parameter.parking_state_machine_arn[0]`;
  - `module.host.aws_ssm_parameter.config["root_volume_gb"]` and `config["volume_parking"]`;
  - `module.control_app[0]`: `aws_iam_role_policy.parking[0]`, `aws_iam_role_policy.parking_ux[0]`,
    `aws_scheduler_schedule_group.parking[0]`, `aws_iam_role.scheduler[0]`, `aws_iam_role_policy.scheduler[0]`;
  - `module.remote_start[0].aws_iam_role_policy.parking[0]`.
- Update in place:
  - `module.host.aws_ssm_parameter.config["data_volume_gb"]` (30 → 100);
  - `module.host.aws_dlm_lifecycle_policy.daily` (`ENABLED` → `DISABLED`);
  - `module.control_app[0].aws_lambda_function.control` (environment: state machine,
    parking settings, `EBS_GB` 130, `VOLUME_INIT_USD_PER_GIB` 0.0036);
  - `module.control_app[0].aws_iam_role_policy.control` (loses `ec2:StartInstances` and
    `kms:CreateGrant`);
  - `module.remote_start[0].aws_lambda_function.start` (environment);
  - `module.remote_start[0].aws_iam_role_policy.lambda` (loses `ec2:StartInstances`).
- Forget, "will no longer be managed by Terraform" (not destroyed, not detached):
  `module.host.aws_ebs_volume.data_v2[0]` and `module.host.aws_volume_attachment.data_v2[0]`.
- Nothing for `module.host.aws_instance.host`; no destroy and no replace. If the counts
  differ but the guard says OK, compare the lists above and stop on anything unexplained.

Validate the definition the apply will create, as in 1.9, and apply:

```sh
tfp show -json "$WORK/apply2.tfplan" | jq -r '.resource_changes[] | select(.address == "module.parking[0].aws_sfn_state_machine.parking") | .change.after.definition' >"$WORK/asl.json"
aws stepfunctions validate-state-machine-definition --type STANDARD --definition "file://$WORK/asl.json" --query '[result, length(diagnostics)]' --output text   # OK 0
tfp apply "$WORK/apply2.tfplan" && rm -f "$WORK/apply2.tfplan"
```

Expected: `Apply complete! Resources: 32 added, 6 changed, 0 destroyed.`

Post-checks:

```sh
SM_ARN=$(tfp output -raw volume_parking_state_machine_arn)
aws stepfunctions describe-state-machine --state-machine-arn "$SM_ARN" --query status --output text   # ACTIVE
aws events describe-rule --name agent-host-parking-stopped --query State --output text              # DISABLED
aws events describe-rule --name agent-host-parking-reconcile --query State --output text            # DISABLED
aws ssm get-parameters --names /agent-host/config/volume_parking /agent-host/config/data_volume_gb /agent-host/config/root_volume_gb --query 'Parameters[].[Name,Value]' --output text   # enabled, 100, 30
aws dlm get-lifecycle-policies --query 'Policies[].[Description,State]' --output text                 # the agent host policy DISABLED
tfp state list | grep -c data_v2                                                                      # 0
attached | jq '.Volumes | length'                                                                     # 2: nothing was detached
tfp plan -input=false -var=volume_parking_triggers_enabled=false                                      # No changes.
```

Until step 5.2 every plan needs `-var=volume_parking_triggers_enabled=false`; without it
the plan shows the two rules turning `ENABLED`, which is Apply 3.

3.6 Optional: simulate the restore permissions of the ops role. This checks the
policy logic only; the real proof is the restore of step 6.3. Write the context with
your real instance id and zone, never commit it:

```sh
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
AZ=$(aws ec2 describe-instances --instance-ids "$INSTANCE_ID" --query 'Reservations[0].Instances[0].Placement.AvailabilityZone' --output text)
jq -n --arg i "$INSTANCE_ID" --arg az "$AZ" --arg size 100 '[
  {ContextKeyName: "aws:RequestTag/Project", ContextKeyValues: ["agent-host"], ContextKeyType: "string"},
  {ContextKeyName: "aws:RequestTag/AgentHostInstance", ContextKeyValues: [$i], ContextKeyType: "string"},
  {ContextKeyName: "aws:RequestTag/AgentHostRole", ContextKeyValues: ["data"], ContextKeyType: "string"},
  {ContextKeyName: "aws:TagKeys", ContextKeyValues: ["Name","Project","ManagedBy","AgentHostInstance","AgentHostRole","AgentHostCycle","AgentHostSourceSnapshot"], ContextKeyType: "stringList"},
  {ContextKeyName: "ec2:AvailabilityZone", ContextKeyValues: [$az], ContextKeyType: "string"},
  {ContextKeyName: "ec2:VolumeType", ContextKeyValues: ["gp3"], ContextKeyType: "string"},
  {ContextKeyName: "ec2:VolumeSize", ContextKeyValues: [$size], ContextKeyType: "numeric"},
  {ContextKeyName: "ec2:Encrypted", ContextKeyValues: ["true"], ContextKeyType: "boolean"},
  {ContextKeyName: "ec2:ParentSnapshot", ContextKeyValues: ["arn:aws:ec2:us-east-1::snapshot/snap-00000000000000000"], ContextKeyType: "string"}
]' >"$WORK/ctx.json"
aws iam simulate-principal-policy --policy-source-arn "arn:aws:iam::$ACCOUNT:role/agent-host-parking-ops" --action-names ec2:CreateVolume --resource-arns "arn:aws:ec2:us-east-1:$ACCOUNT:volume/*" --context-entries "file://$WORK/ctx.json" --query 'EvaluationResults[].EvalDecision' --output text   # allowed
jq '(.[] | select(.ContextKeyName == "ec2:VolumeSize") | .ContextKeyValues) = ["101"]' "$WORK/ctx.json" >"$WORK/ctx-neg.json"
aws iam simulate-principal-policy --policy-source-arn "arn:aws:iam::$ACCOUNT:role/agent-host-parking-ops" --action-names ec2:CreateVolume --resource-arns "arn:aws:ec2:us-east-1:$ACCOUNT:volume/*" --context-entries "file://$WORK/ctx-neg.json" --query 'EvaluationResults[].EvalDecision' --output text   # implicitDeny (the simulation discriminates)
```

An `implicitDeny` on the first command is not a reason to edit IAM: write it down in the
issue and continue. Step 6.3 is the real test, and step 7.7 says what to do if it is denied.

## 4. Seed

4.1 Tag the live volumes. The parking roles cannot do it, and the state machine only
touches volumes with these tags.

```sh
ROOT_VOL=$(aws ec2 describe-volumes --filters "Name=attachment.instance-id,Values=$INSTANCE_ID" Name=attachment.device,Values=/dev/sda1 --query 'Volumes[0].VolumeId' --output text)
DATA_VOL=$(aws ec2 describe-volumes --filters "Name=attachment.instance-id,Values=$INSTANCE_ID" Name=attachment.device,Values=/dev/sdg --query 'Volumes[0].VolumeId' --output text)
case "$ROOT_VOL/$DATA_VOL" in vol-*/vol-*) echo VOLUME-IDS-OK ;; *) echo STOP ;; esac
aws ec2 create-tags --resources "$ROOT_VOL" --tags Key=Project,Value=agent-host "Key=AgentHostInstance,Value=$INSTANCE_ID" Key=AgentHostRole,Value=root Key=Name,Value=agent-host-root
aws ec2 create-tags --resources "$DATA_VOL" --tags Key=Project,Value=agent-host "Key=AgentHostInstance,Value=$INSTANCE_ID" Key=AgentHostRole,Value=data Key=Name,Value=agent-host-data
vols   # two rows: in-use 30 /dev/sda1 root, and in-use 30 /dev/sdg data
```

4.2 Preconditions: the instance is `stopped`, nothing is running and the lock is free.

```sh
aws ec2 describe-instances --instance-ids "$INSTANCE_ID" --query 'Reservations[0].Instances[0].State.Name' --output text   # stopped
aws stepfunctions list-executions --state-machine-arn "$SM_ARN" --status-filter RUNNING --query 'length(executions)'       # 0
aws dynamodb get-item --table-name agent-host-parking --consistent-read --key '{"pk":{"S":"lock"},"sk":{"S":"lock"}}' --query 'Item' --output text   # None
```

4.3 Run the seed. It takes snapshots and verifies them, and never detaches or deletes.

```sh
SEED_EXEC=$(aws stepfunctions start-execution --state-machine-arn "$SM_ARN" --name "seed-$(date -u +%Y%m%dT%H%M%SZ)" --input '{"action":"park","mode":"seed","trigger":"manual"}' --query executionArn --output text)
wait_exec "$SEED_EXEC"
aws stepfunctions describe-execution --execution-arn "$SEED_EXEC" --query output --output text | jq '{outcome, cycle_id, phase_durations_s}'
exec_secs "$SEED_EXEC"
```

Expected: `seed:snapshotting` with a rising `progress`, then `seed:verifying`, then
`phase=seeded`; status `SUCCEEDED`, `"outcome": "seeded"`. It takes minutes, because the
first snapshot is a full one.

4.4 Confirm the verified snapshots:

```sh
aws ec2 describe-snapshots --owner-ids self --filters "Name=tag:AgentHostInstance,Values=$INSTANCE_ID" Name=tag:AgentHostParking,Values=cycle --output json >"$WORK/seed-snaps.json"
jq -r '.Snapshots[] | [.State, .VolumeSize, (.Tags | from_entries | .AgentHostRole, (.AgentHostVerified // "UNVERIFIED"))] | @tsv' "$WORK/seed-snaps.json"
jq -e --arg k "$KMS_ARN" --arg r "$ROOT_VOL" --arg d "$DATA_VOL" '.Snapshots | length == 2 and all(.State == "completed" and .Encrypted and .KmsKeyId == $k and ((.Tags | from_entries) as $t | $t.AgentHostVerified != null and $t.Project == "agent-host" and (($t.AgentHostRole == "root" and .VolumeId == $r) or ($t.AgentHostRole == "data" and .VolumeId == $d))))' "$WORK/seed-snaps.json" >/dev/null && echo SEED-SNAPSHOTS-OK || echo STOP
attached | jq '.Volumes | length'   # 2
ds                                  # v=1 phase=seeded ...
```

4.5 Hold the seed snapshots during the validation window (retention skips them, and
an IAM `Deny` protects them); step 8.2 releases them:

```sh
aws ec2 create-tags --resources $(jq -r '.Snapshots[].SnapshotId' "$WORK/seed-snaps.json") --tags Key=AgentHostRetain,Value=hold
```

If the seed fails, `ds` shows `phase=failed at=<phase> err=<code>`: see the
[error codes](operations.md#volume-parking-error-codes). The volumes are untouched. An
unverified snapshot left by a failed seed would later block a restore from snapshots
(`newer_unverified_snapshot`). After you understand the error, delete only the
snapshots that `jq` printed as `UNVERIFIED`, while the volumes still hold the data
(`aws ec2 delete-snapshot --snapshot-id <id>`; the Recycle Bin keeps them 7 days), and
repeat 4.2 and 4.3.

## 5. First start through the state machine, then Apply 3

5.1 Start. The restore finds the tagged live volumes attached and only starts the instance.

```sh
make up   # "restore: requested ...", then "up in <N>s"; write N down
R_EXEC=$(aws stepfunctions list-executions --state-machine-arn "$SM_ARN" --max-results 1 --query 'executions[0].executionArn' --output text)
aws stepfunctions describe-execution --execution-arn "$R_EXEC" --query output --output text | jq '{outcome, volumes: (.volumes | map_values({source, size_gb}))}'   # started; source "attached"
ds   # phase=started
```

The "Agent host listo" email arrives once. With `make ssh`, `cat` both markers: they
hold the values from step 2.

5.2 Apply 3: turn the triggers on, with the host running.

```sh
tfp plan -input=false -out="$WORK/apply3.tfplan"
tfp show -json "$WORK/apply3.tfplan" | scripts/plan-guard.sh apply3
tfp apply "$WORK/apply3.tfplan" && rm -f "$WORK/apply3.tfplan"
aws events describe-rule --name agent-host-parking-stopped --query State --output text     # ENABLED
aws events describe-rule --name agent-host-parking-reconcile --query State --output text   # ENABLED
```

Expected plan: `Plan: 0 to add, 2 to change, 0 to destroy.` (both rules
`"DISABLED" -> "ENABLED"`) and `PLAN-GUARD apply3: OK (0 create, 2 update, 0 forget, 0 delete)`.

## 6. First cycle

**IRREVERSIBLE:** the first park deletes the live root and data volumes once their
snapshots are verified. From then on the data lives in snapshots, and every start
recreates the volumes.

6.1 Before: `SEED-SNAPSHOTS-OK` holds, `make status` is healthy and the markers are written.

6.2 Park:

```sh
make down    # "stopped i-..."
sleep 30
PARK_EXEC=$(aws stepfunctions list-executions --state-machine-arn "$SM_ARN" --max-results 1 --query 'executions[0].executionArn' --output text)
aws stepfunctions describe-execution --execution-arn "$PARK_EXEC" --query input --output text | jq -e '.action == "park" and .trigger == "ec2-stopped"' >/dev/null && echo PARK-STARTED || echo 'STOP: no park yet; wait a minute and list again'
wait_exec "$PARK_EXEC"
aws stepfunctions describe-execution --execution-arn "$PARK_EXEC" --query output --output text | jq '{outcome, phase_durations_s}'   # "parked"
exec_secs "$PARK_EXEC"   # park duration; write it down
```

Expected phases: `park:detaching`, then `park:snapshotting` with progress, then
`park:verifying`, then `parked`. Then check:

```sh
aws ec2 describe-volumes --filters "Name=tag:AgentHostInstance,Values=$INSTANCE_ID" --query 'length(Volumes)'   # 0
attached | jq '.Volumes | length'                                                                             # 0
aws ec2 describe-volumes --filters Name=status,Values=available Name=tag:Project,Values=agent-host --query 'length(Volumes)'   # 0
aws ec2 describe-snapshots --owner-ids self --filters "Name=tag:AgentHostInstance,Values=$INSTANCE_ID" Name=tag:AgentHostParking,Values=cycle --query 'Snapshots[].[StartTime,State,VolumeSize,Tags[?Key==`AgentHostRole`]|[0].Value,Tags[?Key==`AgentHostVerified`]|[0].Value]' --output table   # 4 rows (2 seed, 2 park), completed and verified
tfp plan -input=false   # No changes. (the instance without volumes is not replaced, #59)
```

6.3 Restore from snapshots:

```sh
make up   # "restore: requested (volumes are recreated from snapshots; this takes a few minutes)", then "up in <N>s"; write N down
R_EXEC=$(aws stepfunctions list-executions --state-machine-arn "$SM_ARN" --max-results 1 --query 'executions[0].executionArn' --output text)
aws stepfunctions describe-execution --execution-arn "$R_EXEC" --query output --output text | jq '{outcome, volumes: (.volumes | map_values({source, size_gb}))}'   # started; root snapshot 30, data snapshot 100
exec_secs "$R_EXEC"
attached | jq -r --arg k "$KMS_ARN" '.Volumes[] | [.Attachments[0].Device, .Size, .VolumeType, (.KmsKeyId == $k)] | @tsv'   # /dev/sda1 30 gp3 true; /dev/sdg 100 gp3 true
tfp plan -input=false   # No changes.
```

On the host (`make ssh`):

```sh
lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINT
df -h / /home/agent                                                       # / about 29G, /home/agent about 98G
systemctl show -p Result agent-host-data-grow.service                     # Result=success
journalctl -b -u agent-host-data-grow.service --no-pager | grep -i grow   # "growing the data filesystem ... (online)"
cat /home/agent/.parking-marker-64 /var/lib/agent-host/parking-marker-64   # the same values as in step 2
exit
```

The "Agent host listo" email arrives once. If the restore ends `failed` with
`create_failed` or `aws_error`, go to [7.6](#7-rollback-by-step) and [7.7](#7-rollback-by-step).

6.4 Phone: the checklist
[Manual acceptance on the phone](control-app.md#manual-acceptance-on-the-phone-human-after-64-activates-the-flag).
Its fast start costs about the snapshot GiB × 0.0036 USD (cents).

6.5 Second round, as the [first-use acceptance](operations.md#first-use-acceptance-human)
asks: `make down` (record the park duration), then a manual reconcile while parked, then
`make up` (record `up in`).

```sh
REC_EXEC=$(aws stepfunctions start-execution --state-machine-arn "$SM_ARN" --name "reconcile-manual-$(date -u +%Y%m%dT%H%M%SZ)" --input '{"action":"reconcile","trigger":"manual"}' --query executionArn --output text)
wait_exec "$REC_EXEC"
aws dynamodb get-item --table-name agent-host-parking --consistent-read --key '{"pk":{"S":"state"},"sk":{"S":"current"}}' --output json | jq '.Item.last_retention'   # no errors; nothing deleted yet (keep last 3 and 7 daily, seed held)
```

6.6 Orphan check: [operations.md](operations.md#check-for-orphaned-volumes-and-hidden-costs).

6.7 Evidence for the issue (numbers only): `up in` (live baseline, first start through the
state machine, the two restores from snapshots), park durations, phases seen, sizes
30/100, no orphan volumes, phone checklist result.

## 7. Rollback by step

- **7.1 Pre-checks, rehearsal:** nothing to undo. Delete the plan file.
- **7.2 Apply 1:** the data volume is untouched (the moves only change state addresses).
  If the new bundle misbehaves, the host still works through SSM. The fix is a revert PR
  through the pipeline, then a reviewed apply.
- **7.3 Apply 2 (IRREVERSIBLE in Terraform):**
  - Never set `enable_volume_parking = false`: the plan fails on purpose.
  - Without parking: the triggers are already off. Also pause park and reconcile by setting
    the String parameter `/agent-host/config/volume_parking` to anything but `enabled` in
    the Systems Manager console (park and reconcile then end as `disabled`; the next apply
    restores it).
  - `make up` still starts through the restore, which reuses the attached volumes.
  - **Before the first park only:** if the state machine cannot start the host, the
    volumes are still attached, and `aws ec2 start-instances --instance-ids "$INSTANCE_ID"`
    starts it normally (the CLI refuses this on purpose).
  - Managing the live volume with Terraform again needs a new issue (import into
    `data_live` with the flag off, human).
- **7.4 Tags:** `aws ec2 delete-tags --resources "$ROOT_VOL" "$DATA_VOL" --tags Key=AgentHostInstance Key=AgentHostRole`.
- **7.5 Seed or Apply 3:**
  - For a failed seed, see 4.5.
  - Triggers, immediately: `aws events disable-rule --name agent-host-parking-stopped`
    and the same for `agent-host-parking-reconcile`.
  - Triggers, persistently: plan and apply with `-var=volume_parking_triggers_enabled=false`
    ([kill switch](operations.md#kill-switch-pause-parking-and-go-back-to-live-volumes-human)).
- **7.6 A park or restore failed:**
  - Any park failure leaves the volumes in place and alerts. Read `ds`, fix the cause, then
    `make up` (it reattaches the live volumes and starts) or run a manual reconcile (it
    finishes the park).
  - A restore that failed after a park: retry `make up`, then a manual reconcile.
  - If both fail, [recover manually from a snapshot](operations.md#recover-manually-from-a-snapshot-human):
    1. disable the triggers;
    2. pick the newest verified snapshot per role;
    3. `aws ec2 create-volume` with the cycle tags, gp3, `--encrypted --kms-key-id alias/agent-host`,
       30 GiB root and 100 GiB data;
    4. attach the root at `/dev/sda1` and the data at `/dev/sdg`;
    5. `aws ec2 start-instances`.
  - A snapshot deleted by mistake can come back from the Recycle Bin within 7 days
    (`aws ec2 restore-snapshot-from-recycle-bin`).
- **7.7 IAM denied on the first restore** (`UnauthorizedOperation` in the error cause or
  the ops logs):

  ```sh
  aws logs filter-log-events --log-group-name /aws/lambda/agent-host-parking-ops --filter-pattern UnauthorizedOperation --max-items 5 --query 'events[].message' --output text
  aws sts decode-authorization-message --encoded-message '<encoded message>' --query DecodedMessage --output text | jq '{action: .context.action, conditions: .context.conditions}'
  ```

  Recover the host as in 7.6 with your own credentials. Then open an issue and a fix PR
  that removes **only** the condition that is not evaluated (`ec2:ParentSnapshot` or
  `ec2:VolumeType`, as #60 foresaw), and record it in #64.
- **7.8 Cleanup:** deleted DLM snapshots cannot be recovered. Cycle snapshots deleted by
  retention stay 7 days in the Recycle Bin.

## 8. Cleanup and measured cost

8.1 Window: at least 7 days after step 6, at least two successful park and restore
cycles, and a verified snapshot per role newer than the seed.

8.2 Release the seed hold. The seed snapshots become regular cycle snapshots; retention
may delete them later, and the Recycle Bin keeps them 7 days.

```sh
aws ec2 describe-snapshots --owner-ids self --filters Name=tag-key,Values=AgentHostRetain "Name=tag:AgentHostInstance,Values=$INSTANCE_ID" --query 'Snapshots[].SnapshotId' --output text
aws ec2 delete-tags --resources <seed-snapshot-id> <seed-snapshot-id> --tags Key=AgentHostRetain
```

8.3 **IRREVERSIBLE:** delete the DLM and pre-parking snapshots. They are not in the
Recycle Bin. One by one, only when no volume comes from them, following
[DLM and pre-parking snapshots](operations.md#dlm-and-pre-parking-snapshots):

```sh
aws ec2 describe-snapshots --owner-ids self --filters Name=tag:Snapshot,Values=daily --query 'Snapshots[].[SnapshotId,StartTime,VolumeSize]' --output table
aws ec2 describe-volumes --filters Name=snapshot-id,Values=<snapshot-id> --query 'length(Volumes)'   # 0, otherwise keep it
aws ec2 delete-snapshot --snapshot-id <snapshot-id>
```

The DLM policy itself stays `DISABLED` and managed by Terraform.

8.4 `rm -rf "$WORK"`.

8.5 Measured cost. After at least 7 days with the host mostly stopped (Cost Explorer
lags about a day, and each request costs 0.01 USD):

```sh
aws ce get-cost-and-usage --time-period Start=<YYYY-MM-DD>,End=<YYYY-MM-DD> --granularity DAILY --metrics UnblendedCost \
  --filter '{"Tags":{"Key":"Project","Values":["agent-host"]}}' --group-by Type=DIMENSION,Key=USAGE_TYPE --output json |
  jq -r '.ResultsByTime[] | .TimePeriod.Start as $d | .Groups[] | [$d, .Keys[0], (.Metrics.UnblendedCost.Amount | tonumber * 1000 | round / 1000)] | @tsv'
```

Take the days the host was stopped all day, add their cost and multiply by 30 to get
the stopped baseline. Compare it with the days of 1.8 (about 7.50 USD/month with live
volumes) and with the [README estimate](../README.md#estimated-cost) (about 2.70–3.00).
On stopped days `EBS:VolumeUsage.gp3` should be about 0, and the snapshot usage about the
used GiB × 0.05 / 30. The KMS key may not carry the `Project` tag: if the account only
hosts this project, repeat without `--filter` grouped by `SERVICE`. Post the numbers in
the issue; that closes the acceptance "the measured baseline goes down".
