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

## Limits

- `reserved_concurrent_executions = 1`: at most one invocation runs at a time.
- The role can only `ec2:StartInstances` on the host, `ec2:DescribeInstances`
  (which does not support resource-level permissions), read the token parameter
  and decrypt it through SSM. There is no stop, terminate or IAM permission.
- Timeout 10 s; ARM64, 128 MB, Python 3.12.

## Token

The host module creates `/agent-host/remote-start/token` as a SecureString
placeholder when `enable_remote_start` is true. Set the real value with the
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
