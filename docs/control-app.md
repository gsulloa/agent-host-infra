# Phone control app

A small web app (PWA) to see the host state and to start, stop, hold and pin it
from a phone. It complements the CLI and `agent-host-start`; the host and its
idle watcher do not depend on it.

## Architecture

```text
Phone (PWA, cookie __Host-ahs)
  -> Lambda Function URL (https, auth type NONE; the handler enforces the session)
     -> agent-host-control Lambda (python3.12, arm64, reserved concurrency 2)
        -> EC2: DescribeInstances, StartInstances, StopInstances, CreateTags (IdleShutdown)
        -> with volume parking, instead of StartInstances:
             Step Functions StartExecution (restore, reconcile) and ListExecutions
             EventBridge Scheduler (one-shot restore) in the <name>-parking group
             DynamoDB reads of the parking table and ec2:DescribeSnapshots for the phases
        -> SSM: DescribeInstanceInformation, SendCommand with 3 fixed documents
             -> host: /opt/agent-host/core/bin/agent-host-remote status|hold|stop
        -> SSM SecureStrings: /agent-host/control/token, /agent-host/control/session_key
  Log group /aws/lambda/<name>-control (14 days, CMK alias/agent-host)
  CloudWatch: log metric filter -> ControlAuthFailures -> alarm -> alerts SNS topic (email)
```

- No domain, CloudFront, WAF, VPC, NAT, EIP or security group change. The URL is
  the `*.lambda-url.<region>.on.aws` address and is a sensitive Terraform output.
- The Lambda can only send three SSM documents (`<name>-RemoteStatus`,
  `-RemoteHold`, `-RemoteStop`), each with a fixed command line. It cannot run
  arbitrary shell on the host. The hold seconds are the only input and are
  validated by the document pattern, the Lambda and the host script (max 12 h).
- The host role explicitly denies `ssm:GetParameter*` on `/agent-host/control*`,
  so processes on the host cannot read the app secrets.
- The pairing token and the cookie key are different secrets. A device links once
  with the token and then holds an HMAC-signed cookie (30 days, not sliding).
  Mutating calls also require same-origin JSON headers.

## Activation (human, authorized deployment)

Prod enables the module in `envs/prod/terraform.tfvars` (#20); the module
variable default stays `false`. The apply and the secrets are done by the user or
by the orchestrator with explicit authorization. Follow the "Pre-apply checklist"
in `docs/operations.md` as well.

### Before the apply (read-only)

Run `export AWS_PAGER=""` once in this shell: the AWS CLI pager (`less`) can hide
errors and output.

1. **P1. Account.** Run `aws sts get-caller-identity` and confirm the expected
   account (do not paste the output anywhere).
2. **P2. Key policy.** The log group needs the bootstrap CMK policy:

   ```sh
   key_arn=$(aws kms describe-key --key-id alias/agent-host --query KeyMetadata.Arn --output text)
   aws kms get-key-policy --key-id "$key_arn" --policy-name default --query Policy --output text |
     jq '.Statement[] | select(.Sid == "EncryptProjectLogs") | .Condition'
   ```

   It must list `.../log-group:/aws/lambda/agent-host-*`. If it does not, stop:
   bootstrap must be applied first (human). The `key_arn` variable holds the
   account ID inside the ARN: check it, but do not paste it anywhere (like P1).
   The printed condition also contains the account ID inside the log group ARN: do not paste it anywhere either.
3. **P3. Concurrency quota.**

   ```sh
   aws lambda get-account-settings --query 'AccountLimit.[ConcurrentExecutions,UnreservedConcurrentExecutions]' --output text
   ```

   `agent-host-start` and `agent-host-heartbeat-stop` reserve 1 each; the app
   reserves 2 more. `UnreservedConcurrentExecutions - 2` must stay at or above the
   account minimum (100 with the standard 1000 limit); otherwise request a quota
   increase first.
4. **P4. No name collisions.** Each command must return nothing or NotFound.
   Expected: `get-function` fails with `ResourceNotFoundException`, `get-role`
   with `NoSuchEntity`, and the two listing commands print nothing.

   ```sh
   aws lambda get-function --function-name agent-host-control
   aws iam get-role --role-name agent-host-control
   aws logs describe-log-groups --log-group-name-prefix /aws/lambda/agent-host-control \
     --query 'logGroups[].logGroupName' --output text
   aws ssm list-documents --filters Key=Owner,Values=Self \
     --query "DocumentIdentifiers[?starts_with(Name, 'agent-host-Remote')].Name" --output text
   ```

   If anything exists, do not apply; importing is a human decision. Existing
   `/agent-host/control/*` parameters are fine: Terraform does not manage them
   (#18).
5. **P5. Plan.** Set `TF_VAR_alert_email`, then
   `terraform -chdir=envs/prod plan -out=prod.tfplan`. Expected exactly
   `Plan: 12 to add, 0 to change, 0 to destroy.`, all under `module.control_app[0]`:
   `aws_iam_role.control`, `aws_iam_role_policy.control`,
   `aws_cloudwatch_log_group.control` (with `kms_key_id` = the CMK ARN),
   `aws_lambda_function.control`, `aws_lambda_function_url.control`,
   `aws_lambda_permission.url`, `aws_lambda_permission.url_invoke`,
   `aws_ssm_document.remote_status`, `aws_ssm_document.remote_hold`,
   `aws_ssm_document.remote_stop`, `aws_cloudwatch_log_metric_filter.auth_failed`
   and `aws_cloudwatch_metric_alarm.auth_failed`. Any update, replace or destroy
   (especially in `module.host`, the bundle, secrets or alerts) blocks the apply.
   The saved plan embeds the previous state: always delete it, also if you reject the plan here.
6. **P6. Apply.** Delete the plan whether the apply succeeds, fails or is aborted:

   ```sh
   terraform -chdir=envs/prod apply prod.tfplan; rm -f envs/prod/prod.tfplan
   ```

   If you stop after P5 or interrupt the apply, still run
   `rm -f envs/prod/prod.tfplan`. The secret parameters do not exist until
   step 7; until then nobody can log in.

### After the apply

7. **Set the secrets without printing them.** The values are generated locally
   and written to a private temporary file (`umask 077`, `mktemp`) that the AWS
   CLI reads with `file://` and that is deleted with `rm -f` as soon as the CLI
   returns. The value never reaches argv,
   shell history or the terminal; only the new version number is printed.
   `openssl rand -hex 32` gives 64 hex characters, above the 32-character minimum
   the Lambda requires, never `REPLACE_ME` and without whitespace (the login
   compares the token byte for byte). Do not use `set -x`. Works in zsh (macOS)
   and bash (Linux). Reading the JSON from standard input fails on macOS
   (`Invalid JSON received`), so the helper uses a private temporary file.

   ```sh
   put_control_secret() (
     umask 077
     name=$1
     case $name in
     /agent-host/control/token | /agent-host/control/session_key) ;;
     *) echo 'unknown parameter' >&2; exit 2 ;;
     esac
     if [ "${2-}" = --placeholder ]; then
       value=REPLACE_ME
     else
       value=$(openssl rand -hex 32) || exit 1
       [[ "$value" =~ ^[0-9a-f]{64}$ ]] || { echo 'openssl failed' >&2; exit 1; }
     fi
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
   put_control_secret /agent-host/control/token
   put_control_secret /agent-host/control/session_key
   unset -f put_control_secret
   ```

   The body runs in a subshell, so `value` and `tmp` disappear on exit and the
   `trap` deletes the file even if you interrupt it. `printf` is a builtin, so
   the value does not show in `ps`. `>|` writes even with `noclobber` set
   (`mktemp` already created the file). Nothing overwrites the bytes before
   deletion: `rm -P` has no effect on current macOS and SSD/APFS do not
   guarantee overwrites; the file lives for milliseconds with mode 0600 inside
   the user's temporary directory.
8. **Verify without revealing:**

   ```sh
   for p in token session_key; do
     AWS_PAGER="" aws ssm get-parameter --with-decryption --name "/agent-host/control/$p" \
       --query "[Parameter.Name, Parameter.Version, length(Parameter.Value), Parameter.Value == 'REPLACE_ME']" \
       --output text
   done
   AWS_PAGER="" aws ssm describe-parameters --parameter-filters Key=Name,Option=BeginsWith,Values=/agent-host/control/ \
     --query 'Parameters[].[Name,KeyId,Version]' --output table
   ```

   Each loop line prints `/agent-host/control/<p>  <version>  64  False`; the
   table shows `KeyId` `alias/agent-host` for both. The last column is `True` while the value is still the placeholder (before
   step 7 `get-parameter` fails with `ParameterNotFound`). The value itself is never printed.

   Terraform never reads these parameters, so their values never reach the
   state.
9. **Host bundle.** `agent-host-remote` is already published; if the app reports
   `update_pending`, run `make provision`.
10. **URL.** `terraform -chdir=envs/prod output -raw control_app_url`. It is not a
    credential (the handler requires a session) but it is a sensitive output: do
    not paste it in issues, PRs or chats. Send it to the phone through a private
    channel (AirDrop, Universal Clipboard or typing it). Optional:
    `qrencode -t ansiutf8` for the URL only, never for the token.

## Install on the phone

- iOS: open the URL in Safari, Share, "Add to Home Screen", open it from the icon
  and link it with the token. The home-screen app has its own cookie store, so
  link it there, not in Safari.
- Android: open the URL in Chrome, "Install app", open it and link it.
- Token on macOS with an iPhone and Universal Clipboard:

  ```sh
  AWS_PAGER="" aws ssm get-parameter --with-decryption --name /agent-host/control/token \
    --query Parameter.Value --output text | tr -d '\n' | pbcopy
  ```

  Paste it in the app's token field, then clear the clipboard with
  `pbcopy </dev/null`. The app trims leading and trailing whitespace before
  sending the token.
- Android or no Universal Clipboard: copy it into your password manager from the
  same pipe and paste it from there on the phone. Never use chat, email, notes,
  screenshots or QR for the token.

## Manual acceptance (human, after an authorized deployment)

Keep the evidence free of the URL, token, cookies and account ID.

- [ ] The plan matched the 12 creations; after the apply `terraform plan` shows
  `No changes` (the secrets are not managed by Terraform).
- [ ] The log group uses the CMK:
  `aws logs describe-log-groups --log-group-name-prefix /aws/lambda/agent-host-control --query 'logGroups[].kmsKeyId' --output text`
  equals the CMK ARN, and the first invocations write log lines there.
- [ ] Both secrets have length 64 and `KeyId` `alias/agent-host`.
- [ ] Without a session, `curl -s -o /dev/null -w '%{http_code}' "$URL/api/status"`
  (URL in a shell variable, not printed) returns `401`; a wrong token returns
  `401` and logs `auth_failed`; `index.html` loads (`200`).
- [ ] iOS: "Add to Home Screen" opens standalone with the icon, links, and stays
  linked after closing and reopening. Android: "Install app", standalone,
  maskable icon correct, links and persists.
- [ ] From `stopped`, Start reaches "Ready" with uptime and cost. Record whether
  the start worked: `agent-host-start` starts the same instance without
  `kms:CreateGrant`, so if it works here too, open a follow-up to remove
  `StartEncryptedVolumes`.
- [ ] Hold 1 h sets the hold (status `reason = hold`); clearing it removes it. Pin
  on/off changes the `IdleShutdown` tag and shows on the next tick (confirm the
  cost dialog).
- [ ] Graceful stop runs pre-stop and reaches `stopped`; the forced stop works
  when SSM does not answer.
- [ ] Polling does not keep the host up: with the app open and no runtime
  activity the idle watcher still stops the host.
- [ ] Kill switch (optional): `control_app_paused = true` shows only an in-place
  update of `reserved_concurrent_executions`; the URL answers `429`; revert to
  `false`.
- [ ] Host Deny (`DenyControlAppSecrets`). From a host shell (`make ssh` or
  `make connect`, which use the instance role), each command must fail with
  `AccessDeniedException` and never print a value:

  ```sh
  aws ssm get-parameter --name /agent-host/control/token --with-decryption --query Parameter.Name
  aws ssm get-parameter --name /agent-host/control/session_key --query Parameter.Name
  aws ssm get-parameters --names /agent-host/control/token --query 'Parameters[].Name'
  aws ssm get-parameter-history --name /agent-host/control/token --query 'Parameters[].Name'
  aws ssm get-parameters-by-path --path /agent-host/control --recursive --query 'Parameters[].Name'
  aws ssm get-parameters-by-path --path /agent-host --recursive --query 'Parameters[].Name'
  ```

  The KMS deny is the effective control for recursive reads from `/`: this must
  fail (access denied on decrypt) or return nothing, and never list a control
  parameter:

  ```sh
  aws ssm get-parameters-by-path --path / --recursive --with-decryption \
    --query "Parameters[?starts_with(Name, '/agent-host/control')].Name" --output text
  ```

  Control check that the host still works (prints only a number):

  ```sh
  aws ssm get-parameters-by-path --path /agent-host/common --recursive --with-decryption \
    --query 'length(Parameters)'
  ```

  Use `--region us-east-1` if the host CLI has no default region.
- [ ] Revocation drill (optional). Define `put_control_secret` again from step 7
  first. The first command breaks new links, the second logs the phone out
  within 5 minutes and the third sets a fresh token to link again:

  ```sh
  put_control_secret /agent-host/control/token --placeholder
  put_control_secret /agent-host/control/session_key
  put_control_secret /agent-host/control/token
  unset -f put_control_secret
  ```

  Check with step 8: `True` after the placeholder and `False` at the end.

## Use

The home screen shows the phase (off, starting EC2, booting, starting runtime,
ready, stopping), uptime, session cost and the estimated shutdown time. The
button starts or stops the host (stopping asks for confirmation; if SSM does not
answer it offers a forced stop, which skips the pre-stop hook). Hold keeps the
host up for up to 12 h but never beats max uptime. The shutdown estimate with
a hold is the hold end plus `idle_minutes`. Before the first watcher tick after
boot, the app ignores the `state.json` of the previous boot and shows idle time
since boot. Pin disables idle shutdown and
max uptime until you turn it off.

**Pin cost.** A pinned `m7g.large` costs about $1.97 per day (about $59 per
month), above the $10 budget. The app asks for confirmation and shows a banner
while pinned.

## Volume parking (#62)

Everything here exists only with `enable_volume_parking = true` (on in prod since #64). Without it the app keeps the legacy screen and the new routes answer
`409 parking_disabled`.

**Phases.** The app reads the `DataState` tag of #60 and shows *Restaurando discos,
Conectando discos, Arrancando, Esperando al host, Lista* when starting and
*Apagando, Respaldando N %, Apagada y respaldada* when stopping. The percentage is
the live `Progress` of the cycle snapshots (`DescribeSnapshots`, weighted by volume
size), never lower than the tag. *Esperando al host* turns into *Lista* when
`/api/host` reports healthy. The ETA per phase is the median of the last 10
successful cycles in DynamoDB, the linear extrapolation of the snapshot progress
(from 10 %) or fixed defaults without history; it says which one it used. The
primary button is disabled while the host is restoring, attaching or booting.
Pressing *Encender* during a backup asks for confirmation: the restore of #60
preempts the backup and reattaches the same volumes (while the snapshot is being
verified it waits for it to finish and restores from the new one).

**Start feedback (#73).** Pressing *Encender* paints the start immediately and
only in the client (no web storage): the button becomes "Encendiendo…" (disabled,
with a spinner), the title says "Solicitando encendido…" and the restore steps
and ETA appear before the API answers. The backend `start_eta` (median of the
restore history, or defaults) in the `volume_parking` block is available while
the host can start, so the ETA exists from the first frame. The screen keeps
that optimistic state, and polls every 3 s, until the server confirms the start
(`flow: start`, `failed` or EC2 `pending`/`running`); a 90 s timeout without
confirmation clears it with an explicit message. Repeated clicks never send a
second `POST /api/start` (the backend also answers `restore: in_progress`, shown
as progress). In `booting` and `waiting_host` the screen explains that stopping
cancels the start.

**Cost model.** `GET /api/status` carries `cost.model`. With volume parking it is
`parked`: the powered-off cost is only the snapshots (`/api/parking` shows
the monthly estimate, with a "≤" prefix when AWS did not report snapshot sizes),
and powered on it is the instance plus the volumes per hour (`hourly_usd`,
`volumes_hourly_usd`, `running_hourly_usd`; session and pin include the volumes).
There is no `ebs_monthly_usd_estimate` in this model because the volumes only
exist while the host is on. Without parking the model is `always_on` and the
cost fields are unchanged.

**Polling.** The server suggests the interval (`poll_after_s`: 5 s in transitions,
15 s while backing up, 30 s when parked or failed); ready hosts use 30 s, and the
interval doubles (up to 60 s) after 10 minutes without a phase change. A hidden app
never polls. `/api/status` and `/api/host` run first and `/api/parking` follows
sequentially (concurrency is reserved at 2).

**Scheduled start.** *Encendido programado* creates one EventBridge Scheduler
one-shot schedule named `start-once` in the `<name>-parking` group:
`at(...)` in UTC computed in the browser from the local time (the zone is stored
in the description for display only), `ActionAfterCompletion=DELETE`, at least
2 minutes and at most `control_app_schedule_max_days` (7) days ahead. A second one
answers `409 schedule_exists`; cancelling is idempotent. The schedule starts the
state machine with the fixed input
`{"action":"restore","requested_by":"schedule"}` through a role that can only
`states:StartExecution` that one state machine.

**Fast start.** The switch adds `volume_initialization_rate_mibps` (the configured
300 MiB/s) to the fixed restore input. The request only carries `fast: true|false`;
the rate never comes from the client. The estimated cost is the snapshot GiB times
`volume_init_usd_per_gib`; while that variable is `null` (the default) the app says
the rate is not configured. Prod sets `volume_init_usd_per_gib = 0.0036` (us-east-1, 300 MiB/s
tier, billed per GiB of full snapshot size); a fast start of a host with about 8 GiB of data
in its snapshots costs about 0.03 USD.

**Information and errors.** The *Respaldo y datos* card shows the data state, the
last verified backup (time and size of data and system snapshots), the cost of the
session and of the last cycle and the estimated parked cost. The last backup is the
newest verified snapshot, and the daily
[snapshot retention](operations.md#snapshot-retention) never deletes it. A failed or
stalled cycle shows a fixed Spanish explanation per error code of #60 (never raw AWS
text) and the actions that apply: *Reintentar encendido* (`/api/start`) and
*Reconciliar* (`/api/reconcile`, only when the cycle failed or has been stalled,
with the fixed input `{"action":"reconcile","trigger":"manual"}`). Each code, what
state the volumes are in and what a human does next are in
[Volume parking error codes](operations.md#volume-parking-error-codes); the snapshot
retention alerts are separate from this card and arrive by email only.

**Ready email.** The host publishes once per boot to the alerts topic when the
runtime answers healthy after a restore (see [operations](operations.md#ready-email-volume-parking)).
Web Push is a follow-up.

**IAM and blast radius.** The app role gains, in a separate policy
(`<name>-control-parking-ux`): `dynamodb:GetItem`/`Query` on the parking table
limited to the `state`, `history#restore` and `history#park` partitions;
`kms:Decrypt` only through DynamoDB; `ec2:DescribeSnapshots` (no resource-level
permissions); `scheduler:Create/Get/DeleteSchedule` on `start-*` in the parking
group; and `iam:PassRole` of the Scheduler role to `scheduler.amazonaws.com` only.
With a compromised Lambda the worst case is a recurring schedule in that group
that starts restores, which persists after access is cut: see the revocation steps
below. The new mutating routes use the same cookie, same-origin and
`X-Agent-Host` checks; logs only add the keys `fast`, `schedule` and `reconcile`
(never the time, the zone, ARNs, execution names or snapshot ids).

**Cost.** Fixed cost is 0 USD per month (group, roles and policies are free);
Scheduler, DynamoDB reads and the extra Lambda invocations stay within cents. The
fast start is the only paid extra: the initialized GiB times `volume_init_usd_per_gib`,
and only when the switch is on. The monthly picture of the whole parking model is in
the [README](../README.md#volume-parking-enable_volume_parking--true-58).

### Manual acceptance on the phone (human, after #64 activates the flag)

Do not paste the URL, token, cookies, ARNs or the account id into any evidence.

- [ ] Open the installed app (iOS and Android): version 5 is visible; if it says 4,
      close and reopen it (the service worker changes cache).
- [ ] Parked: *Apagada y respaldada*, the data card shows the last backup, GiB of
      data and system, the parked cost estimate and the ready email as active.
- [ ] Start without fast start: the steps advance in order, the ETA is shown and
      decreases, the button stays disabled until *Esperando al host* with SSM Online.
      Note the real time against the ETA.
- [ ] The *Agent host listo* email arrives once, with the `r-...` cycle.
- [ ] Stop: *Apagando*, *Respaldando N %* (compare with the snapshot `Progress` in
      the console) and *Apagada y respaldada*.
- [ ] Press *Encender* while backing up: the confirmation appears and the host
      starts reattaching the same volumes (`source=live` in the execution output);
      no volume is deleted.
- [ ] Fast start: the cost note (or "Tarifa no configurada") is shown and the new
      volumes carry `VolumeInitializationRate = 300`.
- [ ] Schedule a start 3 minutes ahead: the app shows it in the phone's zone;
      `aws scheduler get-schedule --name start-once --group-name <name>-parking`
      shows `at(...)` in UTC with `ActionAfterCompletion=DELETE`; at the time the
      host starts and the schedule disappears.
- [ ] Create and cancel another schedule; try one 20 days ahead ("Como máximo 7
      días") and a second one ("Ya hay un encendido programado").
- [ ] Optional, only if the owner authorizes it: with `triggers_enabled = false`
      the cycle stalls and the app offers *Reconciliar* after 10 to 15 minutes.
- [ ] With the app open and the runtime idle the watcher still stops the host
      (polling is not activity); Lambda invocations are about 2 to 12 per minute
      while the app is visible and none in the background.

## Rotation and revocation

- Rotate `session_key`: every session ends within 5 minutes (secrets are cached
  for 300 s).
- Rotate the token: only affects new links.
- Lost phone: rotate both. To revoke without an apply, run the revocation drill
  commands (`--placeholder` on the token, rotate `session_key`).
- Kill switch: `control_app_paused = true` sets reserved concurrency to 0 and the
  URL answers `429` (in-place change). It does not cancel a schedule that already
  exists.
- With volume parking, also list and delete the schedules of the group
  (`aws scheduler list-schedules --group-name <name>-parking`, then
  `delete-schedule --name <schedule> --group-name <name>-parking`), because a
  compromised Lambda could have created recurring ones.

## Troubleshooting

| Symptom | Cause |
| --- | --- |
| `401` with the right token | Secrets not set or placeholder. The log has `{"event":"misconfigured"}`. |
| `403` | Missing `Origin`, `Content-Type: application/json` or `X-Agent-Host`. |
| `409 host_unavailable` | The instance is not running or SSM is not Online yet. |
| `409 stopping` | The instance is shutting down; wait until it is stopped. |
| `409 ssm_offline` | Graceful stop impossible; use the forced stop. |
| `409 update_pending` / health `update_pending` | The host has an old bundle: `make provision`. |
| `409 parking_disabled` | `/api/parking`, `/api/schedule` or `/api/reconcile` without volume parking. |
| `409 schedule_exists` / `not_needed` | A scheduled start already exists / nothing to reconcile. |
| `429` | The app is paused (`control_app_paused`) or throttled. |
| `502` | AWS call failed; see the log `code`. |
| `504` | The host did not answer within 10 s. |
| `401` with a pasted token | Whitespace or a newline copied with the token (the app trims it; check the secret itself). |
| Apply fails creating the log group with `AccessDeniedException` on KMS | The key policy lacks the `/aws/lambda/<name>-*` pattern; apply bootstrap first (human). |

Logs are one JSON line per request with a fixed allowlist of keys (never tokens,
cookies, bodies or SSM output). The alarm `<name>-control-auth-failed` fires with
10 failed logins in 5 minutes and notifies the alerts SNS topic (email when
`alert_email` is set).

## Cost

About $0.10 to $0.45 per month with normal use (Lambda, logs for 14 days, one
alarm). Abuse is bounded by concurrency 2 and visible in the alarm and budget.
Polling and SSM commands do not count as activity for the watcher.
The CMK already exists, so there is no extra key cost. With
`enable_control_app = false` nothing is created. With volume parking the status
polling adds DynamoDB reads and `DescribeSnapshots` calls (no charge for the API);
see [Volume parking (#62)](#volume-parking-62).

## Residual risks

- Host role hardening: besides denying the `/agent-host/control*` parameters, the
  host role denies `ssm:GetParametersByPath` on the bare parents
  (`parameter/agent-host` and `parameter/agent-host/`) and denies `kms:Decrypt`
  when the SSM encryption context `PARAMETER_ARN` matches the control parameters.
  The KMS deny is the effective control against recursive path reads; the host
  only reads `/agent-host/common` and `/agent-host/runtime/<rt>`, which are not
  affected.

- `ssm:GetCommandInvocation` has no resource-level permissions: a compromised
  Lambda could read results of other commands in the account. The code only reads
  `CommandId` values it created.
- The remote-start token gets the same host-side denies (SSM read and KMS
  decrypt by `PARAMETER_ARN`); see [remote-start.md](remote-start.md#security).
- With volume parking (#58) `/api/start` does not call `StartInstances`: on a
  `stopped` or `stopping` host it starts a `restore-control_app-*` execution of the
  parking state machine (unless a `restore-*` one is already running) and answers
  `202 {"state","phase","restore"}` (`restore` is `started` or `in_progress`, `phase`
  is `restore:requested` or the current `restore:*` phase); `running`/`pending`
  answer `200`, other states `409`. The role loses `ec2:StartInstances` and
  `kms:CreateGrant` and gains `states:ListExecutions`/`states:StartExecution` on that
  state machine only (separate inline policy). `/api/status` adds the
  `volume_parking` block (phase, progress, step, ETA, error and polling hint, see
  [Volume parking (#62)](#volume-parking-62)) from the `DataState` tag; without
  parking the key is absent.
- The `kms:CreateGrant` statement may be unnecessary; confirm after the first
  start from the app and remove it if so.

## Teardown

The Lambda and the Function URL carry `prevent_destroy`; the secrets are
outside Terraform and survive removing the module (a human deletes them if
desired). Removing the module requires human intervention and is not part of any automated rollback.
To disable quickly, use `control_app_paused = true`.
