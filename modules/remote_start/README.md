# modules/remote_start

Lambda Function URL that starts the agent host from a phone shortcut.

## Contract

- `POST` starts the instance, then returns its state.
- `GET` returns the current state.
- Any other method returns `405`.
- A missing or wrong `Authorization: Bearer <token>` returns `401` before any
  EC2 call. The token is compared in constant time and never logged.
- The response is `{status, instance_id, state}` with no secrets or headers.

## Limits

- `reserved_concurrent_executions = 1`: at most one invocation runs at a time.
- The role can only `ec2:StartInstances` on the host, `ec2:DescribeInstances`
  (which does not support resource-level permissions), read the token parameter
  and decrypt it through SSM. There is no stop, terminate or IAM permission.
- Timeout 10 s; ARM64, 128 MB, Python 3.12.

## Token

Terraform creates `/agent-host/remote-start/token` as a SecureString
placeholder. Set the real value with:

```sh
aws ssm put-parameter --name /agent-host/remote-start/token \
  --type SecureString --value "$(openssl rand -hex 32)" --overwrite
```

Rotate by writing a new value; callers get `401` immediately. No redeploy is
needed because the Lambda reads the parameter on demand (cached per container;
new containers see the new value).

The Function URL is `AuthType=NONE` because the bearer token is the
authentication. Treat the URL and token as sensitive: the URL alone cannot
start the host.
