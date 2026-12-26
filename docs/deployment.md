# Deploy to your own AWS account

This guide deploys the host into an AWS account you control. Deploying is
always an explicit action by a human (or a collaborator the user explicitly
asks), after reviewing the complete plan. The pipeline agents (planner, coder,
reviewer) never run it. Never apply a plan that deletes or replaces resources
without understanding why; see the
[pre-apply checklist](operations.md#pre-apply-checklist).

## Requirements

- An AWS account and credentials allowed to create IAM roles, KMS keys, S3
  buckets, VPC, EC2, Lambda, SSM, CloudWatch, EventBridge, EventBridge Scheduler,
  SNS, Budgets and Data Lifecycle Manager resources, plus Step Functions,
  DynamoDB and Recycle Bin rules when you enable volume parking. Select them with `AWS_PROFILE=<profile>` or your
  usual credential chain, and confirm the account with
  `aws sts get-caller-identity` before planning.
- Terraform 1.11.x (`.terraform-version` pins 1.11.4).
- AWS CLI v2 with the Session Manager plugin, and `jq`.
- An instance type for your architecture available in the region's first
  availability zone (`<region>a`). The default is `m7g.large` (arm64).

## 1. Choose what to change

Keep `region` and `name` identical in `bootstrap/` and `envs/prod/`: the
environment looks up the KMS alias `alias/<name>` and the bucket
`<account-id>-<name>-artifacts` created by bootstrap.

| Where | Variable | Notes |
| --- | --- | --- |
| `bootstrap/terraform.tfvars` | `region`, `name`, `tags` | Bucket names include the account ID, so they do not collide across accounts. |
| `bootstrap/terraform.tfvars` | `github_repo` | Defaults to the upstream repository. Set your fork's `owner/repo`, or `enable_github_oidc = false`: the roles have no permissions and are only prepared for a future CI. |
| `bootstrap/terraform.tfvars` | `create_github_oidc_provider` | Set `false` and import the provider if the account already has the GitHub OIDC provider ([bootstrap/README.md](../bootstrap/README.md)). |
| `bootstrap/terraform.tfvars` | `state_noncurrent_version_days` | Default 30 (whole number, 7–90): days a replaced Terraform state version is kept before S3 deletes it ([bootstrap/README.md](../bootstrap/README.md#recursos-y-costo)). |
| `envs/prod/terraform.tfvars` | `region`, `name`, `arch`, `instance_type` | Committed, non-secret defaults. |
| `envs/prod/terraform.tfvars` | `instance_hourly_usd` | Reference price for cost output; update it when you change region or instance type. |
| `envs/prod/terraform.tfvars` | `root_volume_gb`, `data_volume_gb` | Storage is the main cost while stopped. `data_volume_gb` is a whole number ≥ 20 (default 30). EBS never shrinks in place: on a deployed host follow [Shrink the data volume](operations.md#shrink-the-data-volume-53-human). With volume parking it is the restored size (prod: 100) and the filesystem grows online. |
| `envs/prod/terraform.tfvars` | `enable_volume_parking` | Prod: `true` since #64. A new deployment starts with `false` (Terraform manages `data_live`), then follows [the activation runbook](volume-parking-activation.md). Before its activation apply a human makes Terraform forget `data_live` (`terraform state rm` of `module.host.aws_ebs_volume.data_live[0]` and `module.host.aws_volume_attachment.data_live[0]`, a state rewrite only a human runs), because prod's `removed` blocks only cover `data_v2`. A deployment with the flag off created before #64 moves `data_v2[0]` to `data_live[0]` the same way (`terraform state mv`, human) before applying #64; otherwise the plan forgets its volume and creates a blank one, which the pre-apply checklist forbids. Never set it back to `false` on an activated deployment. With true, read the costs in the [README](../README.md#volume-parking-enable_volume_parking--true-58) and the [runbook](operations.md#volume-parking-58). |
| `envs/prod/terraform.tfvars` | `volume_parking_triggers_enabled` | Kill switch (#63), default true. `false` disables the stopped and daily reconcile rules: no automatic park, reconcile or snapshot retention; manual executions and restores still work ([kill switch](operations.md#kill-switch-pause-parking-and-go-back-to-live-volumes-human)). |
| `envs/prod/terraform.tfvars` | `volume_parking_keep_last`, `volume_parking_keep_daily_days` | Snapshot retention window per role (#63): the newest verified snapshots always kept (1–20, default 3) and one per UTC day for that many days (0–35, default 7). |
| `envs/prod/terraform.tfvars` | `volume_parking_retention_dry_run` | Plans and records the retention without deleting (#63), default false; use it the first week after activation ([retention](operations.md#snapshot-retention)). |
| `envs/prod/terraform.tfvars` | `control_app_schedule_max_days` | Farthest day the phone app can schedule a start (#62, default 7). |
| `envs/prod/terraform.tfvars` | `volume_init_usd_per_gib` | 0.0036 in prod (us-east-1, 201–300 MiB/s tier of the EBS provisioned volume initialization rate, per GiB of full snapshot size; source in terraform.tfvars). Display only. |
| `envs/prod/terraform.tfvars` | `idle_minutes`, `max_uptime_hours`, `monthly_budget_usd` | Shutdown and budget behavior. |
| `envs/prod/terraform.tfvars` | `enable_remote_start`, `enable_control_app` | Phone start shortcut and phone web app. |
| `envs/prod/terraform.tfvars` | `agent_clis`, `agent_host_runtime` | Installed agent CLIs and the runtime adapter under `host/runtimes/`. |
| `envs/prod/local.auto.tfvars` (gitignored) or `TF_VAR_*` | `alert_email`, `agents_pipeline_repo` | Personal values; never commit them. |

SSM parameter paths are fixed under `/agent-host/`, so only one deployment per
account and region is supported. All variables are documented in each
`variables.tf`.

## 2. Bootstrap (once)

Bootstrap keeps its own state locally (`bootstrap/terraform.tfstate`, ignored by
Git): store it somewhere private and safe after the apply.

```sh
cd bootstrap
cp terraform.tfvars.example terraform.tfvars
terraform init
terraform plan -out=bootstrap.tfplan
terraform apply bootstrap.tfplan
terraform output -raw backend_hcl > ../envs/prod/backend.hcl
```

Review the plan before applying and delete `bootstrap.tfplan` afterwards.
`backend.hcl` is ignored by Git. More details: [bootstrap/README.md](../bootstrap/README.md)
(in Spanish).

## 3. Production environment

```sh
cd envs/prod
terraform init -backend-config=backend.hcl
export TF_VAR_alert_email='<email>'
terraform plan -out=prod.tfplan
terraform apply prod.tfplan
```

Without `alert_email` the `alert_email_configured` check warns and the plan
drops the alert subscription and budget notifications: do not apply it. Go
through the [pre-apply checklist](operations.md#pre-apply-checklist), apply soon
after planning and delete `prod.tfplan` afterwards (it contains state values).
Environment details: [envs/prod/README.md](../envs/prod/README.md) (in Spanish).

## 4. Secrets

Secrets live outside the repository and the Terraform state: Terraform does not
create or manage the SecureStrings. The expected names come from
`terraform output -json secret_parameter_names`. Define the
`put_agent_secret` helper from [operations.md](operations.md#secrets) once in
your shell; it keeps values out of argv, shell history and the terminal. Then
create what you use:

```sh
put_agent_secret /agent-host/common/gh_token
put_agent_secret /agent-host/runtime/paseo/daemon_password
put_agent_secret /agent-host/remote-start/token --generate
```

Agent authentication paths are listed in [operations.md](operations.md#secrets).
The control app has its own helper and two secrets; see
[control-app.md](control-app.md). After creating them, refresh the CLI and
re-provision as described next.

## 5. First boot and the local CLI

```sh
./bin/agent-host refresh-config
./bin/agent-host provision
make up
make status
```

`refresh-config` caches the Terraform outputs in `.agent-host.env` (ignored by
Git; read as literal pairs, never executed). `provision` runs while the initial
instance is still online in SSM and installs the secrets set above; later it can
be re-run at any time. Configuration precedence and timeouts:
[operations.md](operations.md#cli-configuration).

Everyday shortcuts: `make up`, `make down`, `make status`, `make ssh`,
`make tunnel`, `make connect`, `make logs`, `make hold`, `make pin`,
`make provision` and `make setup`. `make plan` runs a read-only plan for
`envs/prod`; `make apply` never applies anything.

## 6. Personal setup

```sh
AWS_PROFILE=<profile> make setup
```

The wizard starts the host if needed, checks that the session is not being
recorded, and guides Git identity, nvm and Node for your projects and the
GitHub, Codex and Claude logins as the `agent` user. Approvals happen in your
local browser; steps can be skipped and the command resumed later. A setup lease
keeps the host up for at most 60 minutes. Details:
[operations.md](operations.md#interactive-personal-setup).

## 7. Phone access (optional)

- Web app with status, start, stop, hold and pin: [control-app.md](control-app.md).
- One-tap start from an iOS Shortcut: [remote-start.md](remote-start.md).

## 8. Acceptance

The local gate does not validate AWS. Before relying on the host, go through the
[first-use acceptance](operations.md#first-use-acceptance-human): persistence
across stop/start, automatic idle stop, mount ordering and alert delivery.

## Stopping costs and teardown

A stopped host still pays for EBS, snapshots, the KMS key and alarms (about 7.50
USD/month with defaults, or about 2.70–3.00 USD/month with volume parking, where
only snapshots bill; see the [README](../README.md#estimated-cost)). The
instance, data volume, KMS key and buckets are protected by
`prevent_destroy` and the instance by termination protection. Removing them is a
deliberate, reviewed human operation that this repository does not automate.
`control_app_paused = true` disables the phone web app without removing it.
