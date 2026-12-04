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
| missing env | `500 {"status":"misconfigured"}` |
| AWS failure | `502 {"status":"aws_error"}` |

The `Authorization` header is matched case-insensitively, must start with
`Bearer `, and is compared with `hmac.compare_digest`. The token comes from the
`TOKEN_PARAM_NAME` SecureString. Request headers are never logged.

## Environment

- `INSTANCE_ID`: EC2 instance to start.
- `TOKEN_PARAM_NAME`: SSM parameter with the bearer token.
- `AWS_REGION`: set by Lambda; `AWS_DEFAULT_REGION` is accepted as a fallback.

## Local checks

```sh
python3 -m py_compile lambda/start.py
```
