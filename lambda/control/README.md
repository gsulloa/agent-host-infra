# agent-host-control

Lambda behind a Function URL that serves the phone control app (PWA) and a
small JSON API. Python 3.12, standard library plus the `boto3` bundled with
the runtime. Handler: `app.handler`. See [docs/control-app.md](../../docs/control-app.md)
for activation, installation and operations.

The Function URL has auth type `NONE` by design: the handler enforces a signed
session cookie. The static files are public and carry no data.

## Layout

| File | Purpose |
| --- | --- |
| `app.py` | Router, responses, security headers, audit log |
| `auth.py` | Cookie signing, token check, CSRF check, secret cache |
| `ops.py` | Fixed EC2/SSM calls on the single instance |
| `static/` | PWA: `index.html`, `app.js`, `app.css`, manifest, service worker, icons |

## Environment (no secrets)

`INSTANCE_ID`, `TOKEN_PARAM_NAME`, `SESSION_KEY_PARAM_NAME`, `DOC_STATUS`,
`DOC_HOLD`, `DOC_STOP`, `HOURLY_USD`, `EBS_GB`, `EBS_GB_MONTH_USD`,
`MAX_UPTIME_HOURS`, `MAX_HOLD_HOURS`, `SESSION_DAYS`, `HOST_ALIAS`, optional
`RUNTIME_LOCAL_PORTS`. Missing or invalid values return `500 misconfigured` on
`/api/*`; static files keep working.

## Auth

- `POST /api/session` with `{"token": "..."}` compares the pairing token in
  constant time and answers `204` with the cookie `__Host-ahs`
  (`HttpOnly; Secure; SameSite=Strict; Path=/`), `v1.<exp>.<hmac>`, not sliding.
- A token or session key that is `REPLACE_ME`, empty or shorter than 32
  characters never authenticates. The client receives `401`; the log records
  `{"event":"misconfigured"}`.
- Secrets are cached 300 s, so rotation takes effect within 5 minutes.
- Mutating methods require `Origin: https://<function url host>`,
  `Content-Type: application/json` and `X-Agent-Host: 1`, else `403`.
- Without a cookie the handler calls neither EC2 nor SSM `SendCommand`.

## Endpoints

| Route | Auth | Result |
| --- | --- | --- |
| `GET /`, `/app.js`, `/app.css`, `/manifest.webmanifest`, `/sw.js`, `/icons/*.png` | none | Static files |
| `POST /api/session` | CSRF | `204` + cookie, or `401` |
| `DELETE /api/session` | CSRF | `204` + expired cookie |
| `GET /api/status` | session | Instance state, `phase`, cost, limits |
| `GET /api/host` | session | Health and idle countdowns from the host (cached 10 s); `409 host_unavailable`, `504 probe_timeout`, `502 host_error`, `200 {"health":"update_pending"}` |
| `POST /api/start` | session + CSRF | `202` from stopped; `200` if already pending/running; `409 stopping` |
| `POST /api/stop` `{"force": bool}` | session + CSRF | Graceful via SSM document (`202`), or `StopInstances` when forced; `409 ssm_offline` with hint `force` |
| `POST /api/hold` `{"seconds": int}` | session + CSRF | `0..MAX_HOLD_HOURS*3600`; `200 {"hold_until": N}`; `409 update_pending` |
| `PUT /api/pin` `{"pinned": bool}` | session + CSRF | Writes the `IdleShutdown` tag (`disabled` / `enabled`) |
| `GET /api/connect` | session | SSM, port-forward and SSH commands |

Unknown routes return `404`; known routes with a wrong method return `405`.
When the function is paused (reserved concurrency 0) Lambda itself answers `429`.

## Audit log

One JSON line per request with only these keys: `event`, `action`, `result`,
`http_status`, `duration_ms`, `source_ip`, `request_id`, `hold_seconds`,
`pinned`, `code`. Headers, cookies, bodies, query strings, secrets, SSM output
and exception messages are never logged. `event` is one of `request`,
`login_ok`, `auth_failed`, `action`, `aws_error`, `misconfigured`.

## Local checks

```sh
PYTHONDONTWRITEBYTECODE=1 python3 tests/static/control_handler_test.py
bats tests/static/control-app.bats
```
