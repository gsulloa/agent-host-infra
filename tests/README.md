# Tests

Run with `bats` (not installed in every environment; the gate prints an
`AVISO` when it is missing). Tests are hermetic: no AWS, no root, no network.

```sh
bats -r tests                      # all tests
bats tests/core                    # idle watcher + secrets + data mounting
bats tests/cli                     # literal config and precedence
bats tests/contract                # every runtime adapter
bats tests/static                  # repo invariants
bats tests/terraform               # offline plan of the stopped instance (real provider)
terraform -chdir=modules/parking test # mocked-provider tests of the parking module
terraform -chdir=modules/host test # mocked-provider module tests
bats host/runtimes/paseo/tests     # Paseo adapter fixtures (activity, handoff)
make runtime-check                 # contract tests only
```

## What is covered

- `tests/core/idle-check.bats`: active, idle shutdown, unknown/invalid JSON,
  adapter timeout, restart after three failures, boot grace, pin, hold, max
  uptime, T-5 warning once, concurrent-run lock, numbers with leading zeros in
  state/hold files, holds from a previous boot (mtime). Uses
  `tests/fixtures/runtime-fake` and fake `systemctl`/`wall`; the test creates a
  fake `timeout` itself.
- `tests/core/mount-data.bats`: delayed/missing attachment, bounded retries,
  block identity/root ancestry, aliases, ambiguity, signatures/partitions/busy
  disks, probe failure, UUID mounting, idempotency, dry-run and stale fstab.
  Already mounted volumes recover missing fstab/state after interruption, refuse
  conflicting fstab even in dry-run, and never remount or reformat.
  The Python fake journals every command and never accesses real devices.
- `tests/cli/config.bats`: fake AWS argv verifies file/env/default precedence,
  empty env, tunnel overrides, literal parsing, key allowlist and timeouts.
  Numeric payloads for both arithmetic inputs are rejected before AWS, with
  syntax/range validation, decimal normalization and empty/env/file coverage.
- `tests/static/gate-reproducible.bats` and `tests/core/gate-tools.bats`: pins
  and hashes for every gate tool, hash-locked checkov, installer behavior with
  fake `curl`/`uname`/`uv` (hash checked before extracting, idempotent stamps,
  unsupported platform), preflight versions and the clean-tree fingerprint;
  `tests/core/provision.bats`: `install_awscli_v2` without pipe races.
- `tests/core/secrets.bats`: env materialization, `REPLACE_ME` skip, `0600`,
  no values in output, clear failure without a runtime.
- `tests/contract/runtime-contract.bats`: manifest keys, executable scripts and
  shebangs, activity JSON contract and degradation, `connect --info` secrecy,
  health success/failure, persistent mount dependencies/guard/lifetime and
  preserved unit hardening, `shellcheck`.
- `tests/static/repo-invariants.bats`: no runtime name in generic layers, no
  ingress, cloud-init size, sshd hardening, idle template keys, untracked
  generated/secret files, executable entrypoints, no AWS access keys. Source
  scanning excludes provider caches and still catches real generic-layer code;
  the two daemon-log fixtures must be tracked (stage them before the gate); the
  development guide lists every strict-gate tool, and the README has Mermaid
  diagrams, links the docs and the MIT `LICENSE`.
- `tests/static/plan-drift.bats`: secret SecureStrings ignore `value`/`key_id` and keep `prevent_destroy` (with a parser self-test), the instance ignores `associate_public_ip_address` so a stopped host is not replaced, the bundle object is create-before-destroy, and `alert_email` is checked in prod but never committed.
- `tests/static/secrets-state.bats`: no aws_ssm_parameter resource is a SecureString (or non-literal type), no SSM data source decrypts project secrets, the former secret resources are forgotten with removed blocks with destroy = false, and nothing references them (#18).
- `tests/static/state-lifecycle.bats`: the state bucket lifecycle expires only noncurrent versions after `state_noncurrent_version_days` (default 30, bounded 7–90), removes expired delete markers and aborts incomplete uploads, never expires or transitions the current version nor uses `newer_noncurrent_versions`, and the bucket keeps `prevent_destroy`, versioning and SSE-KMS; mutation self-tests prove each check fails (#48).
- `tests/static/data-volume.bats`: the data volume is the smaller encrypted `data_live` (count by flag) with `prevent_destroy` and daily snapshots on `/dev/sdg`, the original volume and attachment and `data_v2` are only forgotten with `removed` blocks (`destroy = false`) and nothing references them, `data_volume_gb` defaults to 30 with a 20 GiB minimum, the budget exceeds the baseline documented in the README subsection of live volumes (the volume parking subsection must price 130 GiB and the stopped baseline instead), and the runbook covers snapshot, copy, cutover, rollback and manual retirement; mutation self-tests prove each check fails (#53).
- `tests/static/volume-parking.bats`: the instance ignores `root_block_device`/`ebs_block_device` (never `all`) and keeps its launch root, `enable_volume_parking` (default false in the module and variables, `true` in prod tfvars since #64) gates `data_live` and its attachment with `prevent_destroy`, `data_v2` is forgotten with `removed` blocks (`destroy = false`) and never moved or declared, and the cycle sizes and the `volume_parking` output exist; DLM is disabled by the flag (`state = var.enable_volume_parking ? "DISABLED" : "ENABLED"`) and never removed (#63); mutation self-tests prove each check fails (#59).
- `tests/parking/`: Python tests of the volume parking Lambdas and state machine (#60), run by `tests/static/volume-parking-sfn.bats`. `core_test.py`, `ops_test.py` and `guard_test.py` cover the pure logic, every guard condition and the handlers against `fakeaws.py`, an in-memory AWS with failure injection; `asl_test.py` mutates the state machine once per `asl_lint.py` rule; `sim_test.py` runs the real ASL through `sfn_sim.py` with park, restore, seed and reconcile scenarios, a restore interleaved at every step of a park, stale locks and a single-fault sweep, checking after each step that no volume is deleted without a verified snapshot and that every failure alerts once.
- `tests/static/volume-parking-sfn.bats`: the state machine never mentions `DeleteVolume`, only `guard.py` calls `delete_volume` (AST check) and only `iam_guard.tf` grants it, the module stays behind `enable_volume_parking`, the Recycle Bin rule and the `DataState` `ignore_changes` entry exist; mutation self-tests prove each check fails (#60).
- `modules/parking/tests/parking.tftest.hcl`: `terraform test` with mocked providers: Standard workflow without `DeleteVolume`, IAM conditions (only the guard deletes, `kms:ViaService`, no wildcard actions), protected on-demand table, Recycle Bin rule, triggers and input validation (#60).
- `tests/parking/retention_core_test.py`, `retention_test.py` and `retention_static_check.py` (#63): the pure retention plan with explicit negatives (never the latest verified, the restore source, unverified, pending, held, protected, foreign or tied snapshots, frozen roles) and a property test over 500 random sets, the handler against `fakeaws.py` (lock ownership, two fresh plans, dry run, partial errors, simulated IAM) and an AST proof that the only `delete_snapshot` sits in `retention.py` behind every check. `sim_test.py` adds scenarios R1-R8 (ten days of cycles, retention failure, restore during retention, stale takeover, single faults, dry run and a held seed) and the invariants I6-I10.
- `tests/static/volume-parking-retention.bats` (#63): the retention suites, the static delete proof with mutations, the tag-scoped retention role with its `Deny` for held snapshots and the fake IAM mirroring it, retention only behind the reconcile branch, DLM disabled and not removed, the prod kill switch and retention variables, the runbook coverage and the guardrails of the docs.
- `tests/static/parking_docs_check.py` (#63): every error code of `parking_core` and of the control app has a row in the runbook, the runbook sections and every phase exist, and `docs/deployment.md` mentions every `volume_parking_*` variable of prod.
- `tests/cli/start-restore.bats` and `tests/fixtures/setup/aws`: `make up`, `setup` and `handoff` with volume parking (#61): the CLI reads the mode from SSM before starting, restores through the state machine (never `start-instances`), follows a restore already running or its owner, prints sanitized `DataState` phases, honors `RESTORE_TIMEOUT`, fails closed when the mode, the ARN or Step Functions cannot be read, and keeps the direct start when parking is off.
- `tests/static/start_handler_test.py` and `tests/static/control_handler_test.py`: remote start and the control app with parking answer 202 with `phase` and `restore`, are idempotent, never call `StartInstances`, reject an invalid ARN before auth and keep logs to the allowlist (#61).
- `modules/remote_start/tests/remote_start.tftest.hcl` and `modules/control_app/tests/control_app.tftest.hcl`: `terraform test` with mocked providers: flag off adds no policy and no environment key; flag on adds only `states:ListExecutions`/`states:StartExecution` on the state machine and the ARN; input validations (#61).
- `tests/terraform/policy-flag-off.bats`: renders the IAM policy documents of remote start and the control app offline with the locked AWS provider and compares them with the JSON from before #61 (`tests/fixtures/terraform/*_policy_before.json`): identical with the flag off, only `StartInstances` (and `kms:CreateGrant`) gone with it on (#61).
- `tests/static/start_paths_check.py` and `tests/static/start-paths.bats`: inventory of every `StartInstances` call (CLI, both Lambdas, IAM) that must be unreachable with parking on, with a mutation negative per bypass, plus the fixed restore input, the restore IAM scope and the prod wiring (#61).
- `tests/static/host-growth.bats` and `tests/core/mount-data.bats`: the data ext4 grows online when its disk is larger (label and UUID kept, never shrinks or formats), `--grow-only` never mounts or formats, `agent-host-data-grow.service` is installed and ordered after the mount without touching the runtime, `nofail` stays, and cloud-init keeps the default root growth (#61).
- `tests/terraform/activation.bats`: plans the activation offline with the locked AWS provider against a synthetic prod state that still manages `data_v2` (shared setup in `tests/terraform/helpers.bash`): the `removed` blocks forget the volume and attachment (indexed or not) with 0 destroys and the instance unchanged; negatives without the blocks, with `destroy = true` and with the pre-activation configuration (#64).
- `envs/prod/tests/activation.tftest.hcl`: plans the whole prod root with mocked providers and the committed tfvars (flag on, 100 GiB, price 0.0036), also with the triggers off (#64).
- `tests/static/plan-guard.bats`: `scripts/plan-guard.sh` accepts the activation plans (apply 2 and apply 3) and stops on each violated invariant (instance change, deletes, volume creates, wrong forgets, missing parking resources, rules not `DISABLED`, usage errors) (#64).
- `tests/static/activation-runbook.bats`: `docs/volume-parking-activation.md` agrees with the guard phases, plans the activation with the triggers off, validates the state machine, marks the irreversible steps and applies only saved plans (#64).
- `tests/terraform/stopped-instance.bats`: plans the extracted `aws_instance.host` offline with the locked AWS provider (fake credentials, unreachable endpoints, `-refresh=false`) against synthetic states of a stopped instance without volumes; needs `envs/prod/.terraform` initialized, which the gate does (skipped without it unless `STRICT=1`) (#59).
- `modules/host/tests/volume_parking.tftest.hcl`: `terraform test` with mocked providers and `command = plan`: flag off keeps the managed volume and publishes no new SSM parameters, flag on creates none and publishes the cycle sizes, `root_volume_gb` is validated (#59).
- `tests/static/alerts.bats`: the alerts SNS topic uses the CMK (no `alias/aws/sns`), the key and topic policies scope CloudWatch and EventBridge by account and ARN, the host reaches the key only via SNS, and the heartbeat, cpu-idle and auth-failure alarms notify the topic while keeping their stop actions.
- `tests/static/remote-start.bats`: the start handler returns `401` before any
  EC2 call and the token/URL configuration stays start-only.
- `tests/static/heartbeat-stop.bats`: the heartbeat-stop Lambda ignores unrelated
  events, stops only the configured instance (stubbed SDK) and is wired as the
  composite alarm action with an alarm-scoped invoke permission.
- `tests/core/remote.bats`: `agent-host-remote` status allowlist and size, health,
  corrupt state, limits, hold validation and bounds, stop order (pre-stop,
  runtime stop, sync, deferred poweroff) and its fallbacks, usage errors; status
  ignores a hold from a previous boot and never emits leading-zero numbers.
- `tests/cli/handoff.bats`: `make handoff` / `agent-host handoff` with real git in
  temporaries and the fake `aws`: invalid briefs, branches, providers, titles,
  holds and origins never reach AWS or the remote; dirty or untracked trees,
  default branch, detached HEAD and rejected pushes (never forced); host
  start/probe/hold/run order, hold defaults and precedence, missing helper or
  adapter, remote error mapping without raw text, and Makefile values that
  travel by environment only.
- `tests/core/handoff.bats`: the host helper (protocol probe, validation,
  fast-forward-only branch preparation, branch in use or diverged, clone and
  origin checks, result ids, privilege drop and no history-rewriting commands).
- `host/runtimes/paseo/tests/handoff.bats`: the adapter against the fake CLI
  (exact argv, prompt after `--`, exit codes 2/3/4, no pairing commands).
- `tests/core/pipeline.bats`: pipeline install/refresh flow with fakes, including
  that a SIGTERM to the `--user` shell stops the running step (PID/file based, no
  fixed sleeps) and releases the refresh lock.
- `tests/core/setup.bats` and `tests/core/debpin.bats`: Git installer pin and
  Ubuntu origin anchored at the start of the URL field; `debpin_upstream` rejects
  an empty or non-numeric upstream after stripping epoch and revision.
- `tests/static/secret-docs.bats`: no `--value` or `/dev/stdin` secrets anywhere
  in the repo, guides use `put_agent_secret`, no comments in pasteable `sh`
  blocks, and the documented helper runs in bash and zsh with
  `tests/fixtures/secrets/aws` (real argv and temporary path, `noclobber`,
  failures, rejected names and values).
- `tests/static/pipeline-contract.bats`: no pipeline plan is tracked and
  `.claude/plans/` is ignored (also by `git grep --untracked`), role instructions are
  identical across Claude, Codex and OpenCode, planners end with a PR summary, coders
  never stage plans, reviewers check the summary, and the OpenCode planner may only
  edit local plans.
- `tests/static/personal-data.bats` with `tests/static/personal_data_scan.py`:
  tracked (and staged) files contain no `/Users/<name>` or non-host
  `/home/<name>` paths, non-placeholder AWS profiles, real emails (only
  example/`.invalid`/`.test`/noreply), 12-digit account IDs outside provider lock
  files, real instance IDs or Function URLs. Findings print only path, line and
  kind. Offending samples are built at runtime in temporary repos. Pending
  sibling issues: `.claude/plans/` (#31) and the profile in
  `scripts/check-codex.py` (#32) are excluded; prose mentions without an
  assignment context are not detected.
- `tests/static/md-links.bats` with `tests/static/md_links_check.py`: every
  relative link, image and reference definition in tracked Markdown files
  (outside code) points to a tracked file or directory inside the repository,
  and fragments match a GitHub heading anchor of the target (duplicates `-1`,
  `-2`). External URLs are skipped. Negative samples are built at runtime in
  temporary repos.
- `tests/static/control-app.bats` and `tests/static/control_handler_test.py`:
  control Lambda with a stubbed SDK (auth, CSRF, routes, operations, logs,
  caches, headers), PWA invariants (no inline script, no injection sinks,
  manifest, icons reproducible, service worker version) and Terraform guard rails.
  `tests/static/control_app_dom_test.mjs` runs `app.js` with a minimal DOM in node
  (pin and hold send the values the user chose; polling and stale status never
  override the switch). The secret helper in `docs/control-app.md` is executed in
  bash and zsh with the shared fake `aws` (`tests/fixtures/secrets/aws`): real
  argv, leftovers by real path and `noclobber`.
- `host/runtimes/paseo/tests`: fixture-driven activity and health/connect tests.

- Volume parking UX (#62): `tests/static/control_parking_core_test.py` (pure
  helpers: DataState parser, ETA, view table, error text, schedule validation,
  costs), `tests/static/control_parking_test.py` (endpoints with fake DynamoDB,
  Scheduler, Step Functions and EC2), the parking cases of
  `tests/static/control_app_dom_test.mjs` (phases, ETA, confirmations, schedule,
  errors, polling), `tests/static/control-parking.bats` (static guards with
  negatives for the schedule, the Scheduler and app IAM, the flag gating, the PWA
  and the host unit), `tests/core/ready-notify.bats` (the host ready email) and the
  parking runs of `modules/control_app/tests/control_app.tftest.hcl`.

## Fixtures

- `tests/fixtures/runtime-fake`: env-controlled adapter for core tests.
- `tests/fixtures/paseo/{paseo,paseo-fail}`: fake CLI.
- `tests/fixtures/secrets/aws`: fake `aws ssm put-parameter` for documented helpers.
- `tests/fixtures/bin/{aws,sleep,systemctl,systemd-run,wall}`: minimal fakes (`aws` records `sns publish` in
  `FAKE_AWS_SNS_LOG`; `sleep` returns at once only with `FAKE_SLEEP_LOG` set).
- `host/runtimes/paseo/fixtures`: anonymized `paseo ls` and daemon-log windows.

## Not covered here

Real AWS behavior needs a human: apply, SSM timing, idle poweroff, DLM
snapshots, SNS delivery, Function URL 401/405, nmap (zero ingress) and pairing.
See the acceptance table in the plan and `docs/operations.md`.

## Setup fixtures

`tests/cli/setup.bats` also covers the legacy and AWS CLI v2 (`aws: [ERROR]: `)
error formats, spoofed or multiline stderr, unexpected exit codes and
operations, and verifies that only the error class (never raw AWS text) is
printed. `tests/cli/ssm-commands.bats` covers stopped, stopping, pending and
SSM-not-Online hosts for `provision`/`hold`/`logs`/`connect`/`ssh`/`tunnel`, the
`InvalidInstanceId` race, and regressions for `stop`, `up` and `status`.

`tests/cli/setup.bats` and `tests/core/setup.bats` use
`tests/fixtures/setup/{aws,tool,pty.py}`. The Python standard-library PTY gives
stdin/stdout/stderr real terminal descriptors. Fake AWS records only argv and
returns documents, health, bundle capability and session status without network
access. Fake CLIs model OAuth/API/absent/failing sessions and temporary diagnostic
canaries. Fake Git delegates only configuration to real Git under a temporary
HOME; clone, nvm downloads and all logins are fakes.

Coverage includes recording/default/unknown SSM preferences, TTY/identity errors,
clean environment, literal Git identity, unsafe repositories and symlink escapes,
partial/existing clones, no global URL rewrites, idempotent nvm profiles and
system PATH isolation, versioned login flags, cache privacy, retry/skip/quit,
summary confidentiality, exact lease cleanup/signals and bounded expiry.
`tests/core/idle-check.bats` covers setup leases alongside operator hold, pin and
max uptime. These tests require Python 3 and Git, with no AWS, root or live login.

The privileged supervisor's Linux systemd/proc/mount checks and actual signed
package/download installation are not exercised end to end on the workstation.
Only an explicitly authorized host rehearsal can validate those integrations,
provider/device policies, real shell profiles, browser flows and disconnect
behavior. Keep that operational acceptance pending.

Setup regression tests distinguish the real SSM behavior (transport 0 regardless
of remote exit) from the result enum channel. Missing/corrupt/mismatched records,
read/publication failures, one-shot consumption, expiry/stale cleanup and local
interruption cannot become success; login canaries remain only on the mock TTY.
Git XDG regressions use real Git and a temporary HOME: file and ancestor symlinks
remain untouched, while a regular XDG file keeps identity/unrelated settings and
the fixed GitHub helper. Root choice quit/EOF and deadline are tested separately
with a real PTY. No remote login/output parsing or AWS operation is used.
