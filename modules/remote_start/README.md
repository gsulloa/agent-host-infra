# modules/remote_start

Lambda Function URL that starts the agent host from a phone shortcut.

## Contract

- `POST` starts the instance, then returns its state.
- `GET` returns the current state.
- Any other method returns `405`.
- A missing or wrong `Authorization: Bearer <token>` returns `401` before any
  EC2 call. The token is compared in constant time and never logged.
- The handler fails closed: a token that is `REPLACE_ME`, empty or shorter than
  32 characters returns `401` and logs `{"event":"misconfigured"}`.
- The response is `{status, instance_id, state}` with no secrets or headers.

## Volume parking (#61)

With `volume_parking_enabled = true` and `parking_state_machine_arn` (both come
from `envs/prod` behind `enable_volume_parking`) the function never starts the
instance directly:

- `POST` on a `stopped` or `stopping` instance starts a `restore-remote_start-*`
  execution of the parking state machine with a fixed input (unless a `restore-*`
  execution is already running) and returns `202`
  `{status:"accepted", instance_id, state, phase, restore}`: `restore` is `started`
  or `in_progress`, `phase` is `restore:requested` or the current `restore:*`
  phase of the `DataState` tag.
- `running` and `pending` return `200` without starting anything; other states
  return `409`. `GET` returns `200` with the current `phase` (or `null`).
- IAM: `ec2:StartInstances` is removed and a separate inline policy allows only
  `states:ListExecutions` and `states:StartExecution` on that state machine.
- With the flag off the role, policies and environment are unchanged.

## Limits

- `reserved_concurrent_executions = 1`: at most one invocation runs at a time.
- The role can only `ec2:StartInstances` on the host (not with volume parking), `ec2:DescribeInstances`
  (which does not support resource-level permissions), read the token parameter
  and decrypt it through SSM. There is no stop, terminate or IAM permission.
- Timeout 10 s; ARM64, 128 MB, Python 3.12.

## Token

The token lives in the SecureString `/agent-host/remote-start/token`, which
Terraform does not create or manage (#18). Create or rotate it with the
`put_agent_secret` helper from
[docs/operations.md](../../docs/operations.md#secrets):

```sh
put_agent_secret /agent-host/remote-start/token --generate
```

Rotate by running it again. The token is cached at most 5 minutes per
container, so the rotation takes effect within 5 minutes. No redeploy is needed.

The Function URL is `AuthType=NONE` because the bearer token is the
authentication. Treat the URL and token as sensitive: the URL alone cannot
start the host.
