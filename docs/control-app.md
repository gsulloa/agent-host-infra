# Phone control app

A small web app (PWA) to see the host state and to start, stop, hold and pin it
from a phone. It complements the CLI and `agent-host-start`; the host and its
idle watcher do not depend on it.

## Architecture

```text
Phone (PWA, cookie __Host-ahs)
  -> Lambda Function URL (https, auth type NONE; the handler enforces the session)
     -> agent-host-control Lambda (python3.12, arm64, concurrency 2)
        -> EC2: DescribeInstances, StartInstances, StopInstances, CreateTags (IdleShutdown)
        -> SSM: DescribeInstanceInformation, SendCommand with 3 fixed documents
             -> host: /opt/agent-host/core/bin/agent-host-remote status|hold|stop
        -> SSM SecureStrings: /agent-host/control/token, /agent-host/control/session_key
  CloudWatch: log metric filter -> ControlAuthFailures -> alarm (no notification action)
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

The module is off by default (`enable_control_app = false`).

1. Verify the Lambda concurrency quota: `aws lambda get-account-settings`. The
   app reserves 2; `agent-host-start` already reserves 1.
2. Set `enable_control_app = true` in `envs/prod/terraform.tfvars` and review the
   complete `terraform plan`. Expected: creations of the app resources, an
   in-place update of `aws_iam_role_policy.host` (the deny statement) and of
   `/agent-host/config/bundle_key`, and a **replace** of the
   `aws_s3_object.host_bundle` object because `host/` changed. Any other replace
   or destroy must be investigated; replacements need explicit human approval.
3. Apply. Set the secrets outside the repository:

   ```sh
   aws ssm put-parameter --overwrite --type SecureString --key-id alias/agent-host \
     --name /agent-host/control/token --value "$(openssl rand -hex 32)"
   aws ssm put-parameter --overwrite --type SecureString --key-id alias/agent-host \
     --name /agent-host/control/session_key --value "$(openssl rand -hex 32)"
   ```

   Read the token with `aws ssm get-parameter --with-decryption` when you need to
   link a device. While a secret is `REPLACE_ME`, empty or shorter than 32
   characters, nobody can authenticate.
4. Publish `agent-host-remote` to the host: `make provision`.
5. Get the URL: `terraform -chdir=envs/prod output -raw control_app_url`.

## Install on the phone

- iOS: open the URL in Safari, Share, "Add to Home Screen", open it from the icon
  and link it with the token. The home-screen app has its own cookie store, so
  link it there, not in Safari.
- Android: open the URL in Chrome, "Install app", open it and link it.

## Use

The home screen shows the phase (off, starting EC2, booting, starting runtime,
ready, stopping), uptime, session cost and the estimated shutdown time. The
button starts or stops the host (stopping asks for confirmation; if SSM does not
answer it offers a forced stop, which skips the pre-stop hook). Hold keeps the
host up for up to 12 h but never beats max uptime. Pin disables idle shutdown and
max uptime until you turn it off.

**Pin cost.** A pinned `m7g.large` costs about $1.97 per day (about $59 per
month), above the $40 budget. The app asks for confirmation and shows a banner
while pinned.

## Rotation and revocation

- Rotate `session_key`: every session ends within 5 minutes (secrets are cached
  for 300 s).
- Rotate the token: only affects new links.
- Lost phone: rotate both. To revoke without an apply, put `REPLACE_ME` in the
  token and rotate `session_key`.
- Kill switch: `control_app_paused = true` sets reserved concurrency to 0 and the
  URL answers `429` (in-place change).

## Troubleshooting

| Symptom | Cause |
| --- | --- |
| `401` with the right token | Secrets not set or placeholder. The log has `{"event":"misconfigured"}`. |
| `403` | Missing `Origin`, `Content-Type: application/json` or `X-Agent-Host`. |
| `409 host_unavailable` | The instance is not running or SSM is not Online yet. |
| `409 stopping` | The instance is shutting down; wait until it is stopped. |
| `409 ssm_offline` | Graceful stop impossible; use the forced stop. |
| `409 update_pending` / health `update_pending` | The host has an old bundle: `make provision`. |
| `429` | The app is paused (`control_app_paused`) or throttled. |
| `502` | AWS call failed; see the log `code`. |
| `504` | The host did not answer within 10 s. |

Logs are one JSON line per request with a fixed allowlist of keys (never tokens,
cookies, bodies or SSM output). The alarm `<name>-control-auth-failed` fires with
10 failed logins in 5 minutes; it has no notification action yet because the
alerts SNS topic is not encrypted with the CMK and does not allow
`cloudwatch.amazonaws.com`. Check it in the CloudWatch console.

## Cost

About $0.10 to $0.45 per month with normal use (Lambda, logs for 14 days, one
alarm). Abuse is bounded by concurrency 2 and visible in the alarm and budget.
Polling and SSM commands do not count as activity for the watcher. With
`enable_control_app = false` nothing is created.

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
- The remote-start token has the same host-side exposure the control secrets no
  longer have; a follow-up adds the same deny.
- The `kms:CreateGrant` statement may be unnecessary; confirm after the first
  start from the app and remove it if so.

## Teardown

The Lambda, the Function URL and the secrets carry `prevent_destroy`. Removing
the module requires human intervention and is not part of any automated rollback.
To disable quickly, use `control_app_paused = true`.
