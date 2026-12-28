# agent-host-infra

An on-demand AWS virtual machine for AI coding-agent orchestrators that turns
itself off when nobody is using it.

Terraform and Bash provision a single EC2 host where long-running coding agents
(Claude Code, Codex) work under an orchestrator runtime (currently the Paseo
daemon, behind a pluggable adapter). The host has no inbound ports, is reached
only through AWS Systems Manager, keeps its work on an encrypted persistent
volume and stops itself after 30 idle minutes. A local CLI, a phone web app and
an iOS Shortcut start it again on demand.

## Why

Coding agents run for minutes or hours, often while the developer is away from
the laptop. Running them on a laptop ties them to an open lid; running them on
an always-on VM pays for compute that sits idle most of the day. This project
makes the VM behave like a laptop that sleeps:

- **Pay for compute only while agents work.** An idle watcher stops the instance
  after `idle_minutes` without activity, with a warning five minutes before.
- **Keep the work.** Repositories, sessions and agent logins live in a separate,
  encrypted `gp3` data volume. With live volumes (the default) daily DLM snapshots
  back it up; with volume parking the root and data volumes are saved as verified
  snapshots every time the host stops and recreated when it starts. Stop/start
  loses nothing either way.
- **Nothing listens on the internet.** The security group has no inbound rules;
  administration goes through SSM Session Manager and the runtime is reached
  through its outbound relay or an SSM port forward.
- **Layered safety nets.** A maximum uptime, a CloudWatch heartbeat alarm that
  stops a host whose watcher died, EC2 state-change alerts and an AWS budget make
  sure a forgotten or broken host does not keep billing.

## Architecture

```mermaid
flowchart LR
    dev["Workstation<br/>bin/agent-host CLI and make"]
    phone["Phone<br/>web app or iOS Shortcut"]
    relay["Runtime relay<br/>outbound connection only"]
    mail["Operator email"]

    subgraph aws["AWS account, one region"]
        subgraph vpc["VPC: one public subnet, no NAT, no EIP"]
            host["EC2 host, Ubuntu 24.04 arm64<br/>IMDSv2 only, egress-only security group<br/>runtime, agent CLIs, idle watcher"]
        end
        ebs[("EBS gp3 data volume<br/>/home/agent, CMK-encrypted")]
        dlm["Data Lifecycle Manager<br/>daily snapshots, live volumes only"]
        sfn["Step Functions volume parking<br/>park, restore, daily reconcile, retention"]
        snaps[("EBS snapshots<br/>root and data, CMK")]
        rbin["Recycle Bin<br/>deleted cycle snapshots, 7 days"]
        ssm["Systems Manager<br/>Session Manager, Run Command,<br/>Parameter Store SecureStrings"]
        artifacts[("S3 artifacts<br/>content-addressed host bundle")]
        tfstate[("S3 Terraform state")]
        kms["KMS customer managed key<br/>EBS, S3, SSM, logs, SNS"]
        cw["CloudWatch<br/>heartbeat metric and composite alarm"]
        lstop["Lambda heartbeat-stop"]
        lstart["Lambda start<br/>Function URL and bearer token"]
        lcontrol["Lambda control app<br/>Function URL and session cookie"]
        events["EventBridge<br/>EC2 state changes"]
        sns["SNS alerts topic"]
        budget["AWS Budgets"]
    end

    dev -->|"SSM session or port forward"| ssm
    ssm -->|"agent channel opened by the host"| host
    dev -.->|"reviewed Terraform deploys"| tfstate
    phone -->|HTTPS| lstart
    phone -->|HTTPS| lcontrol
    phone -.->|"runtime client"| relay
    host -->|outbound| relay
    lstart -->|"StartInstances"| host
    lcontrol -->|"start, stop, pin tag"| host
    lcontrol -->|"three fixed SSM documents"| ssm
    host --- ebs
    dlm -->|snapshots| ebs
    events -->|"stopped"| sfn
    lstart -->|"restore"| sfn
    lcontrol -->|"restore, schedule"| sfn
    sfn -->|"create, attach, start"| host
    sfn -->|"snapshot, verify, delete volumes"| snaps
    snaps -.-> rbin
    host -->|"bundle at boot"| artifacts
    host -->|"config and secrets"| ssm
    host -->|"heartbeat every 60 s"| cw
    cw -->|"heartbeat missing"| lstop
    lstop -->|"StopInstances"| host
    cw --> sns
    events --> sns
    host -->|"T-5 warning"| sns
    sns --> mail
    budget --> mail
```

| Component | Role |
| --- | --- |
| `modules/network` | Dedicated VPC with one public subnet and an egress-only security group (HTTPS, HTTP, NTP and any port the runtime manifest declares). No NAT gateway, Elastic IP or VPC endpoints. |
| `modules/host` | The EC2 instance, its IAM role, the persistent data volume and snapshot policy, SSM parameters, the host bundle upload, alarms, the alerts topic and the monthly budget. |
| `host/` | What runs on the instance: a provisioner that downloads the bundle by hash, materializes secrets, mounts the data volume, installs pinned agent CLIs and the runtime, plus the idle watcher (systemd timer). |
| `host/runtimes/<name>` | Runtime adapters behind a small [contract](docs/runtimes.md) (`install`, `health`, `activity`, `connect`, `pre-stop`...). Terraform reads the manifest; the generic layers never name a runtime. |
| `modules/parking` | Optional volume parking (`enable_volume_parking`): the Step Function that parks the root and data volumes as verified snapshots when the host stops and restores them when it starts, the guard that alone can delete a volume, the snapshot retention and the Recycle Bin rule. |
| `modules/remote_start` | Start-only Lambda behind a Function URL for a one-tap phone shortcut. |
| `modules/control_app` | Phone web app (PWA) to see status, start, stop, hold and pin the host. |
| `bootstrap/` | One-time root: Terraform state bucket, artifacts bucket, KMS key and inert GitHub OIDC roles for a future CI. |

## Lifecycle

```mermaid
stateDiagram-v2
    [*] --> Stopped
    Stopped --> Booting: make up, web app or Shortcut
    Booting --> Active: SSM online and runtime healthy
    Active --> Idle: no agent activity
    Idle --> Active: activity, hold or pin
    Idle --> Warned: idle for idle_minutes minus 5
    Warned --> Active: activity, hold or pin
    Warned --> Stopping: idle for idle_minutes
    Active --> Stopping: make down, web app stop or max uptime
    Stopping --> Stopped: pre-stop hook, then EC2 stop
```

- `make up` starts the instance, waits for SSM and runtime health and prints how
  to connect. `make down` runs the runtime pre-stop hook and stops it.
- **Activity** is what the runtime adapter reports (a running agent or recent
  client requests), the `make setup` lease, a live hold or the pin. SSM shells,
  SSH and open port forwards do **not** count.
- `make hold ARGS=2h` keeps the host up for a while; holds end at the next stop.
  `make pin ARGS=on` disables idle shutdown and max uptime until unpinned.
- The first `boot_grace_minutes` (15) after boot never trigger an idle stop. A
  host started and never used stops `idle_minutes` (30) after boot.
- A warning (wall message and SNS alert) is sent five minutes before an idle stop.
- Unless pinned, the host stops after `max_uptime_hours` (12) even if agents are
  busy.
- Independent of the watcher, a composite CloudWatch alarm stops the instance
  when the watcher heartbeat is missing for 15 minutes while the instance reports
  CPU metrics.

Details, logs and recovery: [docs/operations.md](docs/operations.md). Phone
control: [docs/control-app.md](docs/control-app.md) and
[docs/remote-start.md](docs/remote-start.md).

### Volume parking cycle

With `enable_volume_parking = true` the volumes do not exist while the host is
stopped:

```mermaid
stateDiagram-v2
    [*] --> Parked
    Parked --> Restoring: make up, web app, Shortcut or schedule
    Restoring --> Running: volumes from the latest verified snapshots, attached, started
    Running --> Detaching: EC2 stopped
    Detaching --> Snapshotting: root, then data detached
    Snapshotting --> Verifying: snapshots completed
    Verifying --> Parked: guard checks pass, volumes deleted
    Snapshotting --> Running: start requested, park aborted, volumes reattached
    Detaching --> LiveVolumes: failure, SNS alert
    Snapshotting --> LiveVolumes: failure, SNS alert
    Verifying --> LiveVolumes: guard rejects, SNS alert
    LiveVolumes --> Detaching: daily reconcile or manual retry
    Parked --> Parked: daily reconcile and snapshot retention
```

- A park starts when EC2 reports `stopped`; a restore starts with every `make up`,
  web app start, Shortcut or scheduled start; the reconcile runs daily and by hand.
- No volume is deleted without a `completed`, verified snapshot of that same volume
  taken after the stop; any failure leaves the volumes in place and alerts.
- The phase lives in the `DataState` instance tag (`make status` prints it) and the
  failure codes are in the runbook.
- Runbook, recovery and the kill switch:
  [docs/operations.md](docs/operations.md#volume-parking-58).

## Design decisions

### Security

- **Zero ingress.** The only security group has egress rules only and a test
  fails if an inbound rule appears. There is no SSH port and no public service;
  SSM Session Manager (IAM-authenticated, CloudTrail-audited) is the only
  administration path. SSH, when wanted, is tunneled over SSM.
- **IMDSv2 required** with a hop limit of 1, and termination protection on the
  instance.
- **Least-privilege IAM with explicit denies.** The host role's own policy scopes
  reads to the project's parameter prefix and decrypts only through SSM, S3 and
  SNS. Because the AWS-managed SSM core policy is broader, the secrets meant for
  other components (the control app and the remote start token) are explicitly
  denied by name and by KMS encryption context, which also covers recursive
  path reads. Each Lambda is scoped to the one
  instance: the start function cannot stop, the stop function cannot start, the
  control app can only send three fixed SSM documents and cannot run arbitrary
  commands. None of these roles can terminate the instance.
- **One customer managed key** with rotation encrypts the root and data volumes,
  the state and artifacts buckets, SecureString parameters, Lambda environments,
  log groups and the alerts topic. Buckets are versioned, TLS-only and block
  public access.
- **Secrets stay out of the repository and tfvars.** Terraform does not
  create or manage the secret SecureStrings, so their values never enter the
  state; they are set out of band with helpers that keep them out of argv, shell
  history and the terminal. The Function URLs authenticate in the handler with constant-time
  comparisons and fail closed while a token is missing, a placeholder or too short.
- **Supply chain.** Tool and runtime versions are pinned in
  [`host/versions.env`](host/versions.env) and runtime packages are verified
  against recorded checksums. The host bundle is addressed by its SHA-256, so a
  new bundle never rewrites the instance user data.
- **Destructive changes need a human.** The instance, data volume, key and buckets
  carry `prevent_destroy`; plans that delete or replace
  them are never applied by automation.

### Cost

- **No always-on networking.** No NAT gateway, Elastic IP or interface
  endpoints: the instance uses a public IPv4 address that exists only while it
  runs, behind a security group with no inbound rules.
- **Stop, do not terminate.** The OS powers off with shutdown behavior `stop`,
  so the root volume, packages and caches survive and boot is fast.
- **Several independent ways to stop:** the idle watcher, max uptime, the
  heartbeat alarm and an optional low-CPU alarm (off by default because an agent
  waiting on an LLM can sit near zero CPU).
- **Cheap observability by default:** basic EC2 monitoring, no X-Ray, CloudWatch
  Logs for the host off by default, 14-day retention for Lambda logs.
- **A monthly budget** with alerts at 80 % actual and 100 % forecast.

### Trade-offs

- A **public subnet with a public IPv4** instead of a private subnet with NAT or
  VPC endpoints: far cheaper for a host that is off most of the time, at the
  cost of a public address while it runs (no inbound rules, so nothing answers
  on it) and a small hourly IPv4 charge.
- **On-demand, not Spot:** predictable stop/start with a persistent root volume
  and no interruptions in the middle of an agent run, at a higher hourly price.
- **Public Lambda Function URLs** (`AuthType NONE`) with authentication in the
  handler instead of API Gateway, Cognito or a custom domain: no fixed cost,
  bounded by reserved concurrency and, for the control app, an auth-failure
  alarm.
- **Heuristic idle detection.** Activity comes from the runtime adapter; an SSM
  shell alone does not keep the host up, so long interactive work needs a hold.
- **Single host, single availability zone.** Snapshots protect data, not
  availability.

## Estimated cost

Assumptions: `us-east-1`, on-demand Linux list prices at the time of writing,
default variables (`m7g.large`, 30 GiB root and 30 GiB data `gp3` with live
volumes), control app and remote start enabled, host CloudWatch Logs disabled.
Every figure is an **estimate**: verify with the AWS Pricing Calculator for your
region and date; they exclude taxes, internet egress beyond the free allowance
and any LLM subscriptions or API usage. Two storage models are priced below.

### Live volumes (default, enable_volume_parking = false)

Fixed monthly cost, also while stopped:

| Item | Basis | USD/month |
| --- | --- | --- |
| EBS `gp3` root + data | 60 GiB × 0.08 (`ebs_gb_month_usd`) | 4.80 |
| Data volume snapshots | 7 daily incremental snapshots, about 10 GiB of used data on the volume plus small daily changes × 0.05 | ~0.50 |
| KMS customer managed key | 1 key | 1.00 |
| CloudWatch alarms | 2 metric alarms, 1 composite alarm, 1 control app alarm | ~0.80 |
| Lambda, SNS, S3, EventBridge, SSM standard parameters, Lambda logs | light personal use | ~0.10–0.50 |
| **Baseline** | | **~7.50** |

While running: `estimated_hourly_usd` (0.082 for `m7g.large`) + 0.005 for the
public IPv4 address + about 0.001 for the three custom heartbeat metrics
≈ **0.088 USD/hour**.

| Usage pattern | Running hours/month | Running cost | Total ≈ USD/month |
| --- | --- | --- | --- |
| Stopped all month | 0 | 0 | 7.50 |
| Light: 2 h on 10 days | 20 | 1.76 | 9 |
| Typical: 4 h on 22 workdays | 88 | 7.74 | 15 |
| Heavy: 8 h on 22 workdays | 176 | 15.49 | 23 |
| Always on (pinned 24/7, what idle shutdown avoids) | 730 | 64.24 | 72 |

Bounded mistakes: a host started and never used stops after about 30 minutes
(≈ 0.04 USD); an agent that never goes idle is stopped by max uptime after
12 hours (≈ 1.06 USD); a pin costs about 2.10 USD per day until removed.

Notes:

- `estimated_hourly_usd` comes from the `instance_hourly_usd` variable and is
  not derived from the region or instance type: update it when you change
  either. `make status` and the control app use it for their estimates.
- Storage dominates the idle month. With the default sizes (30 GiB root,
  30 GiB data) the stopped baseline is about 7.50 USD, below the default
  `monthly_budget_usd = 20`; the typical pattern stays under the 80 % alert.
  EBS cannot shrink in place: see
  [Shrink the data volume](docs/operations.md#shrink-the-data-volume-53-human).
- The root volume stays at 30 GiB: shrinking it requires a new instance.
- The budget filters on the `Project` tag, which must be activated as a cost
  allocation tag in Billing; untagged line items are not counted. Treat it as
  an alert, not a hard cap.
- For comparison, a NAT gateway alone costs about 33 USD/month before data
  processing, and the three interface endpoints SSM needs in a private subnet
  cost about 22 USD/month per availability zone.

### Volume parking (enable_volume_parking = true, #58)

With volume parking no EBS volume exists while the host is stopped: the root and
data volumes are saved as snapshots and recreated at every start. Prod
runs volume parking since #64, with 100 GiB of data, which is cheap because the
volumes only bill while they exist. Fixed monthly cost while stopped:

| Item | Basis | USD/month |
| --- | --- | --- |
| Cycle snapshots (root and data) | Billed on unique used blocks, not volume size: about 8–12 GiB across the retained snapshots (root ~4–6 GiB, data in use, daily changes) and the 7-day Recycle Bin × 0.05 | ~0.40–0.60 |
| KMS customer managed key | 1 key | 1.00 |
| CloudWatch alarms | 2 metric alarms, 1 composite alarm, 1 control app alarm | ~0.80 |
| Lambda, Step Functions, DynamoDB (on-demand, PITR), SNS, S3, EventBridge, SSM, Lambda logs | light personal use; the state machine and the daily reconcile stay inside the free transitions | ~0.50–0.60 |
| **Stopped baseline** | | **~2.70–3.00** |

While running: compute and IPv4 as above (≈ 0.088 USD/hour) plus the root
(30 GiB) and data (100 GiB) `gp3` volumes, which exist only while the host runs:
130 GiB × 0.08 / 730 ≈ 0.014 USD/hour, so ≈ **0.102 USD/hour**. Each stop adds an
incremental snapshot (cents) and the volumes live until the park deletes them
(minutes).

| Usage pattern | Running hours/month | Running cost | Total ≈ USD/month | Live volumes, for comparison |
| --- | --- | --- | --- | --- |
| Stopped all month | 0 | 0 | 2.70–3.00 | 7.50 |
| Light: 2 h on 10 days | 20 | 2.04 | 5 | 9 |
| Typical: 4 h on 22 workdays | 88 | 8.98 | 12 | 15 |
| Heavy: 8 h on 22 workdays | 176 | 17.95 | 21 | 23 |
| Always on (pinned 24/7) | 730 | 74.46 | 77 | 72 |

- All figures are estimates at list prices in `us-east-1`. The snapshot line depends
  on the data really in use and on how much it changes: every 10 GiB of used data adds
  about 0.50 USD/month, and the first snapshot after the migration is a full one.
- Always on costs **more** than with live volumes because the data volume is 100 GiB
  instead of 30: pinning the host is the one pattern where parking does not pay.
- The fast start of the control app (a volume initialization rate) is billed
  separately per initialized GiB and is off by default:
  [docs/control-app.md](docs/control-app.md#volume-parking-62).
- Bounded mistakes: a park that fails leaves 130 GiB alive, about 0.35 USD/day, until
  the daily reconcile or a human parks them. Without the retention (kill switch) the
  snapshots only grow by the blocks changed per cycle.
- How to check the real cost and look for orphaned volumes:
  [docs/operations.md](docs/operations.md#check-for-orphaned-volumes-and-hidden-costs).

## Deploy to your own account

Deploying is always an explicit, human-reviewed action; the agents that build
this repository never run it. In short:

1. Install Terraform 1.11 (`.terraform-version` pins 1.11.4), AWS CLI v2 with the
   Session Manager plugin and `jq`, and select credentials for the target
   account.
2. Review `bootstrap/terraform.tfvars.example` (region, name, GitHub OIDC
   settings), plan and apply `bootstrap/` once, and write the generated
   `envs/prod/backend.hcl`.
3. Review `envs/prod/terraform.tfvars`, pass `alert_email` through
   `TF_VAR_alert_email` or a gitignored `local.auto.tfvars`, then plan, check the
   pre-apply checklist and apply `envs/prod/`. A new deployment starts with
   `enable_volume_parking = false` (live volumes) and activates parking with
   [docs/volume-parking-activation.md](docs/volume-parking-activation.md).
4. Create the secrets with the `put_agent_secret` helper from
   [docs/operations.md](docs/operations.md#secrets) (Terraform does not create
   them; `terraform output -json secret_parameter_names` lists the names).
5. Run `./bin/agent-host refresh-config`, `./bin/agent-host provision`,
   `make up` and `make setup`.

The full walkthrough, including variables to adapt and what is not automated, is
in [docs/deployment.md](docs/deployment.md).

## Quality

`make check-strict` is the gate every change must pass on its final commit; it
fails if any required tool is missing or differs from the pinned version
(`make check` runs what is installed and warns about the rest). `make gate-tools`
installs the pinned tools (versions and sha256 in `host/versions.env`) on the Mac
or on the host without sudo. There is no remote CI: the gate is local and
reproducible.

- Terraform: `fmt -check`, `init -backend=false` and `validate` for every root
  and module, `tflint`, `trivy config` and `checkov` (every skip carries a
  justification inline).
- Bash: `shellcheck` and `shfmt` on every shell script, including extensionless
  executables.
- Tests (Bats, Python and Node), all hermetic (no AWS, root or network): the
  idle watcher, data mounting, secrets, the CLI, every runtime adapter against
  the contract, the Lambda handlers with a stubbed SDK, the control app DOM, and
  static invariants such as no ingress, IMDSv2, `prevent_destroy`, plan drift
  guards, alert wiring and IAM scoping.
- Repository hygiene: `gitleaks`, a personal-data scanner (local paths, AWS
  profiles, emails, account and instance IDs, Function URLs), a
  private-reference scanner, a relative link check for every Markdown file and
  validation of the agent configuration.

Real AWS behavior (apply, SSM timing, idle stop, snapshots, alert delivery) is
covered by a manual [first-use acceptance](docs/operations.md#first-use-acceptance-human).
Tool list and commands: [docs/development.md](docs/development.md).

## How it was built

The repository is developed by a small pipeline of AI agents with fixed roles
and gates, driven from GitHub issues:

```mermaid
flowchart LR
    issue["Issue"] --> planner["Planner<br/>local plan: scope, files, tests,<br/>IAM, SG and secrets blast radius,<br/>cost and shutdown"]
    planner --> coder["Coder<br/>implements on a branch,<br/>runs the gate, commits"]
    coder --> pr["Orchestrator<br/>pushes a draft PR"]
    pr --> reviewer["Reviewer<br/>different model, make check-strict,<br/>findings with severity"]
    reviewer -->|"needs fix, at most once"| coder
    reviewer -->|"works and gate green on HEAD"| merge["Squash merge"]
```

- Only the orchestrator pushes, opens pull requests and merges. A merge needs
  the reviewer's "works" verdict and a green `make check-strict` on the current
  head; any new commit invalidates the verdict.
- There is exactly one fix round. If it does not resolve the findings, the
  pipeline stops and asks a human.
- Planner, coder and reviewer never operate AWS or run mutating Terraform.
  Deploying is a separate, explicit request, and plans that delete or replace
  resources need human approval.
- The same role instructions exist for Claude Code, Codex and OpenCode, and a
  test keeps them identical. The reviewer uses a different model from the coder
  whenever the harness allows it.
- Plans are local working files; each pull request carries their summary
  (scope, decisions, cost, blast radius).

Contract and model policy (written in Spanish):
[PIPELINE.md](.claude/pipeline/PIPELINE.md) and
[MODELS.md](.claude/pipeline/MODELS.md). Details in
[docs/development.md](docs/development.md#agent-pipeline).

## Known limitations

- **One host, one environment, one availability zone.** No high availability;
  the subnet is pinned to zone `a` of the region.
- **One deployment per account and region.** SSM parameter paths are fixed under
  `/agent-host/`, even if you change `name`.
- **Idle detection depends on the runtime adapter.** Only the Paseo adapter
  exists; its activity signals come from the daemon's CLI and logs and may need
  updates when the runtime changes.
- **No CI.** GitHub OIDC roles are created without permissions for a future
  activation; the quality gate is local.
- **AWS behavior is validated by hand.** The local gate does not exercise AWS,
  pairing or real shutdown timing.
- **Residual state exposure.** Secret values are no longer in the Terraform
  state, but state versions written by older releases may still hold them until
  the secrets are rotated and those versions are cleaned (see the migration
  runbook in [docs/operations.md](docs/operations.md#migrate-secrets-out-of-the-terraform-state-18-human)). The state bucket
  is private, versioned and encrypted with the project key, and
  expires replaced state versions after 30 days by default (#48).
- **Volume parking reads from snapshots.** The first start after a park loads
  blocks lazily from the snapshot, so the disks are slower until they are warm
  (the optional fast start trades money for speed). A pinned host is not backed
  up until it stops.
- **Optional features not implemented:** Tailscale is documented but disabled.
- **Cost figures are estimates** based on list prices and the assumptions above.

## Repository layout

```text
bootstrap/              state and artifacts buckets, KMS key, inert GitHub OIDC roles
envs/prod/              the single environment: network, host, remote start, control app
modules/network/        VPC, public subnet, egress-only security group
modules/host/           instance, IAM, SSM parameters, data volume, snapshots, alarms, budget
modules/parking/        volume parking: Step Function, guard, snapshot retention, state table
modules/remote_start/   start-only Lambda behind a Function URL
modules/control_app/    phone web app Lambda, fixed SSM documents, auth-failure alarm
host/core/              provisioner, secrets, data mount, bundle fetcher, idle watcher, setup
host/agents/            pinned installers for git, claude-code, codex, gh and openspec
host/runtimes/          runtime adapters: contract template and Paseo
lambda/                 start, heartbeat-stop and control app handlers (Python 3.12)
lambda/parking/         volume parking handlers: ops, guard and snapshot retention
bin/agent-host          local CLI behind the make targets
scripts/                local quality gate and helpers
tests/                  hermetic Bats, Python and Node tests
docs/                   deployment, operations, development and feature guides
```

## Documentation

| Document | Contents |
| --- | --- |
| [docs/deployment.md](docs/deployment.md) | Deploy to your own AWS account |
| [docs/operations.md](docs/operations.md) | CLI, idle shutdown, hold and pin, secrets, snapshots, volume parking runbook, recovery, runtime upgrades |
| [docs/control-app.md](docs/control-app.md) | Phone web app: activation, pairing, security, cost |
| [docs/remote-start.md](docs/remote-start.md) | One-tap start from an iOS Shortcut |
| [docs/runtimes.md](docs/runtimes.md) | Runtime adapter contract and how to add one |
| [docs/development.md](docs/development.md) | Quality gate, tests and the agent pipeline |
| [tests/README.md](tests/README.md) | What each test suite covers |

## License

[MIT](LICENSE).
