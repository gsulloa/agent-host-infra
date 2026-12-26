# lambda/start.py

Python 3.12 handler for the remote-start Function URL. Deployed by
`modules/remote_start`; there is no build step.

## Contract

| Method | Result |
| --- | --- |
| `POST` | `ec2:StartInstances` (idempotent) then `{status, instance_id, state}` |
| `GET` | `{status, instance_id, state}` |
| other | `405 {"status":"method_not_allowed"}` |
| bad/missing bearer | `401 {"status":"unauthorized"}` before any EC2 call |
| unusable token in SSM (placeholder, empty, < 32 chars) | `401 {"status":"unauthorized"}` and log `{"event":"misconfigured"}` |
| missing env | `500 {"status":"misconfigured"}` |
| AWS failure | `502 {"status":"aws_error"}` |

The `Authorization` header is matched case-insensitively, must start with
`Bearer `, and is compared as SHA-256 digests with `hmac.compare_digest`; tokens longer than
256 characters are rejected. The token comes from the `TOKEN_PARAM_NAME`
SecureString. The expected token is cached for at most 300 s; unusable values
and errors are not cached. Request headers are never logged.

## Environment

- `INSTANCE_ID`: EC2 instance to start.
- `TOKEN_PARAM_NAME`: SSM parameter with the bearer token.
- `AWS_REGION`: set by Lambda; `AWS_DEFAULT_REGION` is accepted as a fallback.

## Local checks

```sh
python3 -m py_compile lambda/start.py
python3 tests/static/start_handler_test.py
```

## lambda/stop.py

Handler `stop.handler` of `${name}-heartbeat-stop`, deployed by `modules/host`
as the action of the composite heartbeat alarm. It stops the instance in
`INSTANCE_ID` only when the event comes from `aws.cloudwatch`, matches
`ALARM_ARN` and the new state is `ALARM`; otherwise it returns
`{"stopped": false}`. Tested by `tests/static/heartbeat-stop.bats`.

## lambda/parking/

Handlers of the volume parking Step Function (`modules/parking`, #60); see
[parking/README.md](parking/README.md).
