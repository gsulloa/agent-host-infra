# Remote start

The phone control app ([control-app.md](control-app.md)) is the recommended way
to control the host from a phone; `agent-host-start` below keeps its start-only
contract.

Goal: wake the host from a phone in one action. The host still auto-stops when
idle; this only covers start.

## Option C (implemented): Lambda Function URL + bearer token

1. Terraform creates the `agent-host-start` Lambda, its Function URL and the
   SecureString `/agent-host/remote-start/token` is not managed by Terraform (#18).
2. A human creates or rotates the token with the `put_agent_secret` helper from
   [operations.md](operations.md#secrets) (the value never reaches argv, history
   or the terminal):

   ```sh
   put_agent_secret /agent-host/remote-start/token --generate
   ```

3. Read the URL (it is a sensitive Terraform output):

   ```sh
   terraform -chdir=envs/prod output -raw remote_start_url
   ```

4. Create an iOS Shortcut with a single **Get Contents of URL** action:
   - URL: the Function URL.
   - Method: `POST`.
   - Headers: `Authorization: Bearer <token>`.
   - No body.

   Copy the token to the clipboard without printing it:

   ```sh
   AWS_PAGER="" aws ssm get-parameter --with-decryption --name /agent-host/remote-start/token \
     --query Parameter.Value --output text | tr -d '\n' | pbcopy
   ```

   Paste it in the Shortcut header, then clear the clipboard with `pbcopy </dev/null`.
5. Run the shortcut. `POST` starts the instance and returns
   `{"status":"ok","instance_id":"i-...","state":"pending"}`. A second call is
   idempotent.

`GET` returns the current state, useful for a status shortcut.

### With volume parking (#58)

When `enable_volume_parking` is on, the data and root volumes do not exist while the
host is stopped, so the function never calls `StartInstances`: it starts a restore
of the parking state machine (the volumes are recreated from snapshots and the
instance is started by the state machine). The contract changes only for a stopped
host:

- `POST` on `stopped` or `stopping` returns `202`
  `{"status":"accepted","instance_id":"i-...","state":"stopped","phase":"restore:requested","restore":"started"}`.
  `restore` is `in_progress` when a `restore-*` execution is already running (a second
  tap does not create another one) and then `phase` is the current `restore:*` phase.
- `running` and `pending` return `200` as before; any other state returns `409`.
- `GET` adds `"phase"` (the `DataState` phase, or `null`).
- A restore takes a few minutes; poll `GET` or run `make status` for the phase.

## Security

- The Function URL is `AuthType=NONE`; the bearer token is the authentication.
- Invalid or missing tokens get `401` before any EC2 call.
- The handler fails closed: while the token is `REPLACE_ME`, empty, whitespace or
  shorter than 32 characters, every request gets `401` and the function logs
  `{"event":"misconfigured"}` (no values). `--generate` produces 64 hex characters.
- Tokens are compared as SHA-256 digests in constant time.
- The role can only start/describe the one instance and read/decrypt the token. With
  volume parking it cannot start the instance: it can only list and start executions of
  the parking state machine.
- The host role explicitly denies `ssm:GetParameter*` on `/agent-host/remote-start*`
  and `kms:Decrypt` when the SSM encryption context `PARAMETER_ARN` points at it,
  so agents on the host cannot read the token through the instance profile.
- `reserved_concurrent_executions = 1`.
- There is no stop or terminate permission; use the CLI or the idle watcher.

## Rotation

Run `put_agent_secret /agent-host/remote-start/token --generate` again. The next Lambda container
reads the new token. Each container caches the token for at most 5 minutes, so a
rotation takes effect within 5 minutes; unusable values and SSM errors are never
cached. Callers using the old token get `401` once the cache expires. Update the
Shortcut at the same time.

## Option B (documented, not implemented): workflow_dispatch

A GitHub Actions workflow could call `aws ec2 start-instances` with OIDC. It is
not included in this issue: it needs a workflow, a repository environment and
its own OIDC role. Prefer the Lambda for phone use; use `make up` from a
workstation otherwise.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| `401` | Header is exactly `Authorization: Bearer <token>`; token was rotated |
| `401` with the right token | Token still `REPLACE_ME` or shorter than 32 characters; logs show `{"event":"misconfigured"}` |
| `405` | Shortcut method is `POST` or `GET` |
| `502` | Instance id, region and `ec2:StartInstances` permission (with volume parking, `states:StartExecution`/`states:ListExecutions`) |
| `500` | `INSTANCE_ID` / `TOKEN_PARAM_NAME` environment variables |
