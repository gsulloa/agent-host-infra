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
| `ops.py` | Fixed EC2/SSM calls on the single instance; with volume parking also the restore/reconcile executions, parking table reads, snapshot metadata and the one-shot schedule |
| `parking.py` | Pure helpers of the volume parking UX (DataState view, ETA, error text, schedule validation, costs); no AWS calls |
| `static/` | PWA: `index.html`, `app.js`, `app.css`, manifest, service worker, icons |

## Environment (no secrets)

`INSTANCE_ID`, `TOKEN_PARAM_NAME`, `SESSION_KEY_PARAM_NAME`, `DOC_STATUS`,
`DOC_HOLD`, `DOC_STOP`, `HOURLY_USD`, `EBS_GB`, `EBS_GB_MONTH_USD`,
`MAX_UPTIME_HOURS`, `MAX_HOLD_HOURS`, `SESSION_DAYS`, `HOST_ALIAS`, optional
`RUNTIME_LOCAL_PORTS`. With volume parking also `PARKING_STATE_MACHINE_ARN`,
`PARKING_TABLE_NAME`, `SCHEDULE_GROUP`, `SCHEDULER_ROLE_ARN`, `SCHEDULE_MAX_DAYS`,
`FAST_START_RATE_MIBPS`, `VOLUME_INIT_USD_PER_GIB` (empty = no price),
`SNAPSHOT_GB_MONTH_USD` and `READY_EMAIL`. Missing or invalid values return
`500 misconfigured` on `/api/*`; static files keep working.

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
| `POST /api/start` `{"fast": bool}` (optional) | session + CSRF | `202` from stopped; `200` if already pending/running; `409 stopping`. `fast` is only valid with volume parking (`400` otherwise) |
| `POST /api/stop` `{"force": bool}` | session + CSRF | Graceful via SSM document (`202`), or `StopInstances` when forced; `409 ssm_offline` with hint `force` |
| `POST /api/hold` `{"seconds": int}` | session + CSRF | `0..MAX_HOLD_HOURS*3600`; `200 {"hold_until": N}`; `409 update_pending` |
| `PUT /api/pin` `{"pinned": bool}` | session + CSRF | Writes the `IdleShutdown` tag (`disabled` / `enabled`) |
| `GET /api/connect` | session | SSM, port-forward and SSH commands |
| `GET /api/parking` | session | Volume parking only: data state, last backup, costs, fast start estimate, scheduled start; `partial: true` when a read failed |
| `PUT /api/schedule` `{"at": epoch, "tz": "IANA", "fast": bool}` | session + CSRF | Volume parking only: one-shot start (`201`); `400` with `reason`, `409 schedule_exists` |
| `DELETE /api/schedule` | session + CSRF | Volume parking only: idempotent (`200 {"schedule": null}`) |
| `POST /api/reconcile` | session + CSRF | Volume parking only: `202` when the cycle failed or stalled, `409 not_needed` otherwise |

With volume parking `GET /api/status` also carries the `volume_parking` block (`phase`,
`progress`, `flow`, `step`, ETA, `stale`, `can_start`, `error`, `poll_after_s`, and
`start_eta` with `eta_s`, `eta_basis`, `eta_samples` while the host can start).
`cost.model` is `parked` with volume parking (`hourly_usd`, `volumes_hourly_usd`,
`running_hourly_usd`, no `ebs_monthly_usd_estimate`) or `always_on` (unchanged fields).
`GET /api/parking` adds `cost.parked_monthly_upper_bound`.
Without it `/api/parking`, `/api/schedule` and `/api/reconcile` answer
`409 parking_disabled` after the session and CSRF checks.

Unknown routes return `404`; known routes with a wrong method return `405`.
When the function is paused (reserved concurrency 0) Lambda itself answers `429`.

## Audit log

One JSON line per request with only these keys: `event`, `action`, `result`,
`http_status`, `duration_ms`, `source_ip`, `request_id`, `hold_seconds`,
`pinned`, `code`, `restore`, `fast`, `schedule`, `reconcile`. Headers, cookies, bodies, query strings, secrets, SSM output
and exception messages are never logged. `event` is one of `request`,
`login_ok`, `auth_failed`, `action`, `aws_error`, `misconfigured`.

## Local checks

```sh
PYTHONDONTWRITEBYTECODE=1 python3 tests/static/control_handler_test.py
bats tests/static/control-app.bats
```
