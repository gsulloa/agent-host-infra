# control_app

Phone control app: Lambda (`<name>-control`), Function URL, three fixed SSM
command documents, two out-of-band SecureString secrets
(not managed by Terraform) and an auth-failure alarm. See
[docs/control-app.md](../../docs/control-app.md) and
[lambda/control/README.md](../../lambda/control/README.md).

## Resources

- `aws_lambda_function.control` (python3.12, arm64, 256 MB, 15 s, reserved
  concurrency `paused ? 0 : 2`, environment encrypted with the CMK).
- `aws_lambda_function_url.control` (auth type `NONE`, no CORS) and the two
  `aws_lambda_permission` resources for URL invocation.
- `aws_ssm_document.remote_{status,hold,stop}`: private, fixed command lines.
- `removed` blocks forget the former `aws_ssm_parameter.{token,session_key}`
  without deleting them; the secrets are created with `put_control_secret`
  (docs/control-app.md) and never stored in the state (#18).
- `aws_iam_role.control` with an inline policy, log group (14 days, encrypted with the CMK), metric
  filter and alarm notifying the alerts topic.

## Inputs and outputs

See `variables.tf` and `outputs.tf`. `alerts_topic_arn` is the SNS topic notified by the auth-failure alarm. `function_url` is sensitive.

## IAM and blast radius

Start/stop of one instance; `CreateTags` limited to `IdleShutdown` with
`enabled`/`disabled`; `SendCommand` only on the instance and the three
documents; read of its own two parameters; decrypt through SSM and Lambda only.
No `TerminateInstances`, `DeleteTags`, `PutParameter`, `AWS-RunShellScript`,
`iam:*`. `Describe*` and `GetCommandInvocation` use `*` because they have no
resource-level permissions. No security group, VPC, NAT or EIP is involved.

## Volume parking (#61)

With `volume_parking_enabled = true` and `parking_state_machine_arn` (set from
`envs/prod` behind `enable_volume_parking`) `/api/start` starts a
`restore-control_app-*` execution of the parking state machine instead of calling
`StartInstances`, and `/api/status` adds `volume_parking {phase, progress}`.
The role loses `ec2:StartInstances` and `kms:CreateGrant` and gets a separate
inline policy (`<name>-control-parking`) with only `states:ListExecutions` and
`states:StartExecution` on that state machine. With the flag off the role, policies
and environment are unchanged.
