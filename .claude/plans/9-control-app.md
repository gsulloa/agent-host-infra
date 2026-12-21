# Issue #9: app web (PWA) para controlar el agent host desde el teléfono

## Handoff y estado

- Issue: https://github.com/gsulloa/agent-host-infra/issues/9 — "App web (PWA) para controlar el agent host desde el teléfono". Texto completo leído con `gh issue view 9 --repo gsulloa/agent-host-infra`.
- Plan: `.claude/plans/9-control-app.md` (este archivo, sin commitear por el planner).
- Rama: `feat/9-control-app`. Base: `main` en `5b38a24`. Worktree: `/Users/gabrielulloa/.paseo/worktrees/198rmpdt/agent-host-9`.
- PR: pendiente.
- Rol: planner. Etapa G1, ronda 0. Modelo: Claude `opus` (Claude Code, según MODELS.md). Coder previsto: `sonnet`; reviewer: `opus`.
- Resultados previos: la issue trae el diseño y deja 7 preguntas abiertas; el orquestador las resolvió con defaults conservadores (ver "Decisiones revisables"). En paralelo, otro pipeline trabaja la issue #10 sobre `bin/agent-host` y `require_host_online`: **no tocar `bin/agent-host`** y limitar `docs/operations.md` a dos inserciones pequeñas (ver Documentación).
- Una sola rama y una sola PR, organizadas en 5 commits por fase (ver "Orden de commits").
- Planner, coder y reviewer no operan AWS ni ejecutan Terraform mutante. `terraform fmt`, `init -backend=false` y `validate` locales (los que ya corre `make check`) sí están permitidos.

## Decisiones revisables (tomadas por el orquestador para cerrar las preguntas abiertas)

| # | Pregunta de la issue | Decisión | Consecuencia en el plan |
| --- | --- | --- | --- |
| 1 | Autenticación | Token de vinculación (SecureString propio, distinto del de remote-start, `prevent_destroy`, valor inicial `REPLACE_ME` que falla cerrado) + cookie `__Host-ahs` HttpOnly, Secure, SameSite=Strict, firmada con HMAC-SHA256, 30 días, **no deslizante**. Sin passkeys. | `auth.py` con stdlib. Sin dependencias ni paso de build. |
| 2 | Dominio propio | No. Se usa la URL `*.lambda-url.<region>.on.aws`. | Sin CloudFront, ACM, Route 53 ni WAF. |
| 3 | `agent-host-start` | Se mantiene sin cambios y en paralelo. | `modules/remote_start`, `lambda/start.py` y `tests/static/remote-start.bats` no se tocan. |
| 4 | Pin desde el teléfono | Igual que el CLI: on/off indefinido, con confirmación explícita en la UI y aviso de costo por día. Sin lógica nueva en el watcher. | `PUT /api/pin`; banner persistente con pin activo. |
| 5 | SNS | No se modifica el topic `agent-host-alerts`. La alarma `auth_failed` se crea **sin `alarm_actions`** (visible en consola). Seguimiento: issue aparte para migrar el topic a la CMK y permitir `cloudwatch.amazonaws.com`. | El módulo no recibe `alerts_topic_arn`. |
| 6 | Hold máximo | 12 h en UI y API, y validado en el documento SSM (patrón) y en el host (`<= 43200`). | `control_app_max_hold_hours` con validación 1..12 (la issue decía 1..24 y host `<= 86400`; corregido). |
| 7 | Orden con cambios locales | Diseñar contra `main`; no depender de `deploy-agent-host-aws-setup`. | Log group con `kms_key_id = "alias/aws/logs"` (como `remote_start` en main); sin `heartbeat-stop` ni budget de $10. |
| — | Default de activación | `enable_control_app = false` por defecto y explícito en `terraform.tfvars`. | Con el merge no se crea ningún recurso de la app; la activación es un rollout humano. |
| — | `REPLACE_ME` en `lambda/start.py` | Fuera de alcance (issue aparte). La Lambda nueva sí falla cerrado. | No tocar `lambda/start.py`. |

## Correcciones a la issue tras verificar el código real

1. **El host puede leer los secretos de la app (hallazgo de seguridad).** El rol del host adjunta `AmazonSSMManagedInstanceCore` (`modules/host/iam.tf`), que concede `ssm:GetParameter`/`ssm:GetParameters` sobre `*`, y además tiene `kms:Decrypt` sobre la CMK vía SSM y `GetParameter*` sobre `parameter/agent-host/*`. Cualquier proceso del host (incluidos los agentes como `agent`, que alcanzan IMDS) podría leer `/agent-host/control/token` y `session_key`, forjar cookies y, por ejemplo, fijar pin indefinido. **Mitigación incluida:** un statement `Deny` explícito en la política inline del host para `ssm:GetParameter`, `ssm:GetParameters`, `ssm:GetParametersByPath` y `ssm:GetParameterHistory` sobre `parameter/agent-host/control` y `parameter/agent-host/control/*`. Es un cambio in-place de `aws_iam_role_policy.host` y no afecta a `agent-host-secrets` (que lee `/agent-host/common` y `/agent-host/runtime/<rt>` por path). El token de remote-start tiene la misma exposición: se anota como seguimiento, no se cambia aquí.
2. **`/api/status` no puede devolver `ready`.** Solo hace `DescribeInstances` y `DescribeInstanceInformation`; no conoce `health`. La API devuelve `phase ∈ {stopped, starting, booting, runtime_starting, stopping, unknown}` y el **cliente** muestra "Lista" cuando `phase == runtime_starting` y el último `/api/host` devolvió `health == "healthy"`.
3. **Contradicción del placeholder.** La issue dice a la vez `500 misconfigured` y "401 al cliente" cuando el token o la `session_key` valen `REPLACE_ME`. Decisión: el cliente recibe `401 {"status":"unauthorized"}` (no revela estado) y el log registra `{"event":"misconfigured"}`. `500 {"status":"misconfigured"}` queda solo para variables de entorno ausentes. La guía documenta el diagnóstico.
4. **Cuerpo de pin ambiguo.** `{"enabled":true}` puede leerse como "idle shutdown enabled". Se usa `{"pinned": true|false}`; `pinned=true` escribe `IdleShutdown=disabled`.
5. **Hold en el host:** tope `43200` (12 h), no `86400`. Patrón SSM `^(0|[1-9][0-9]{0,4})$` (máx. 99999, tope grueso); el host y la API aplican el tope exacto.
6. **Métrica:** namespace `AgentHost`, nombre `ControlAuthFailures` (la issue escribía `AgentHost/ControlAuthFailures` como si fuera una sola cosa).
7. **Stop forzado:** `ec2:StopInstances` **sin** el flag `Force=True` de EC2 (ese flag omite el flush del SO); "forzado" aquí solo significa "sin pre-stop", como `make down ARGS=--force`.
8. **`/api/start` con la instancia en `stopping`:** EC2 devolvería `IncorrectInstanceState`; se responde `409 {"status":"stopping"}`.
9. **`invoked_via_function_url`:** verificado en el schema del provider `hashicorp/aws 6.74.0` (lock de `envs/prod`): existe en `aws_lambda_permission`. Se crean los dos permisos (`InvokeFunctionUrl` e `InvokeFunction` vía URL).
10. **`__pycache__` en el zip:** los tests importan los módulos de `lambda/control`; sin cuidado se generaría `__pycache__` dentro del directorio empaquetado. Se desactiva el bytecode en los tests y `archive_file` excluye `__pycache__`/`*.pyc`/`README.md`.
11. **Publicar el bundle reemplaza un objeto S3.** `agent-host-remote` cambia el hash de `host/` y `aws_s3_object.host_bundle` tiene `key` = sha256, por lo que el plan mostrará **replace** de ese objeto (patrón ya existente en cada cambio de `host/`) y update in-place de `/agent-host/config/bundle_key`. Por CLAUDE.md, ese apply requiere revisión e intervención humana; se documenta en el rollout.
12. **`docs/operations.md` dice que pin "Creates/deletes" el tag**; en realidad escribe `enabled`/`disabled`. No se corrige aquí para minimizar conflictos con #10; anotado como seguimiento.

## Alcance

Incluye:

- Script de host `host/core/bin/agent-host-remote` (`status`, `hold <seconds>`, `stop`) y sus tests bats.
- Lambda `agent-host-control` en `lambda/control/` (stdlib + boto3 del runtime): router, auth por cookie, operaciones EC2/SSM y estáticos de la PWA.
- PWA: `index.html`, `app.js`, `app.css`, `manifest.webmanifest`, `sw.js` y 4 íconos PNG generados por un script stdlib reproducible.
- Módulo Terraform `modules/control_app/` y su cableado en `envs/prod` con `enable_control_app = false`.
- `Deny` de los secretos de control en el rol del host (`modules/host/iam.tf`).
- Tests: `tests/static/control_handler_test.py` (unittest con boto3 falso), `tests/static/control-app.bats` (invariantes), `tests/core/remote.bats`.
- Documentación: `docs/control-app.md`, `lambda/control/README.md`, `modules/control_app/README.md`, notas en `docs/remote-start.md`, `docs/operations.md`, `README.md`, `tests/README.md`.

Exclusiones (no hacer):

- Cambiar `bin/agent-host`, `lambda/start.py`, `modules/remote_start/*`, el topic SNS o su política, la CMK o `bootstrap/`.
- Cambiar el watcher (`agent-host-idle-check`), `cloud-init.yaml.tftpl`, `host/core/provision`, security groups o `modules/network`.
- Passkeys, Cognito, dominio, CloudFront, WAF, DynamoDB, push notifications, pairing/QR, terminal web, logs del runtime, `make provision` remoto.
- Activar `enable_control_app = true`, `terraform plan/apply`, `put-parameter` ni ninguna operación AWS.
- Arreglar `REPLACE_ME` en `lambda/start.py` y `kms:CreateGrant` en `agent-host-start` (issues aparte).

## Archivos

Nuevos:

```
host/core/bin/agent-host-remote                 (0755)
tests/core/remote.bats
tests/fixtures/bin/systemd-run                  (0755, fake)
lambda/control/app.py
lambda/control/auth.py
lambda/control/ops.py
lambda/control/README.md
lambda/control/static/index.html
lambda/control/static/app.js
lambda/control/static/app.css
lambda/control/static/manifest.webmanifest
lambda/control/static/sw.js
lambda/control/static/icons/icon-192.png
lambda/control/static/icons/icon-512.png
lambda/control/static/icons/maskable-512.png
lambda/control/static/icons/apple-touch-icon-180.png
scripts/gen-control-icons.py
modules/control_app/main.tf
modules/control_app/iam.tf
modules/control_app/ssm.tf
modules/control_app/observability.tf
modules/control_app/variables.tf
modules/control_app/outputs.tf
modules/control_app/versions.tf
modules/control_app/README.md
tests/static/control_handler_test.py
tests/static/control-app.bats
docs/control-app.md
```

Modificados:

```
modules/host/iam.tf            (statement Deny de /agent-host/control*)
envs/prod/main.tf              (module "control_app" con count)
envs/prod/variables.tf         (4 variables nuevas)
envs/prod/outputs.tf           (3 outputs nuevos)
envs/prod/terraform.tfvars     (enable_control_app = false explícito)
docs/remote-start.md           (nota breve)
docs/operations.md             (2 inserciones mínimas)
README.md                      (1 línea)
tests/README.md                (cobertura nueva)
```

`envs/prod/.terraform.lock.hcl` no debe cambiar (mismos providers `aws` y `archive`). `modules/control_app` no lleva lock file (igual que los demás módulos; si `terraform init` lo genera localmente, no commitearlo salvo que los demás módulos lo tengan: hoy no lo tienen).

## Fase 1 — host: `host/core/bin/agent-host-remote`

Bash, `#!/usr/bin/env bash`, `set -euo pipefail`, ejecutable (modo git 100755), sin nombres de runtime (lo verifica `tests/static/repo-invariants.bats`), formateado con `shfmt` y limpio en `shellcheck`. Carga `../lib/common.sh` igual que `agent-host-idle-check` y respeta `AGENT_HOST_ETC`, `AGENT_HOST_STATE_DIR`, `AGENT_HOST_RUNTIME_DIR`, `AGENT_HOST_RUN_AS`, `AGENT_HOST_NOW`, `AGENT_HOST_BOOT_TIME`, `AGENT_HOST_DRY_RUN`.

Constante: `MAX_HOLD_SECONDS=43200`.

Uso: exactamente un subcomando y, solo para `hold`, exactamente un argumento. Cualquier otra combinación (subcomando desconocido, sin argumentos, argumentos extra) → mensaje a stderr y **exit 2**, sin efectos.

### `status`

Imprime en stdout **una sola línea JSON compacta (< 2048 bytes)** y exit 0, aunque falten archivos:

```json
{"v":1,"now":1700000000,"boot_time":1699990000,"health":"healthy",
 "state":{"idle_seconds":120,"decision":"keep","reason":"active","hold_until":0,
          "pinned":false,"uptime_seconds":9990,"updated_at":1699999990,"runtime":"x"},
 "hold_until":0,
 "limits":{"idle_limit_min":30,"boot_grace_min":15,"warn_min":5,"max_uptime_hours":12}}
```

- `now`: `agent_host_now`.
- `boot_time`: `AGENT_HOST_BOOT_TIME` si está definido; si no, la misma lógica que el watcher (`date -d "$(uptime -s)" +%s`, luego `stat -c %Y /proc/1`, luego `now`).
- `health`: `missing` si `${AGENT_HOST_RUNTIME_DIR}/runtime/health.sh` no es ejecutable; si existe, se ejecuta con `run_with_timeout 10`, como `runuser -u "$AGENT_HOST_RUN_AS" --` cuando `AGENT_HOST_RUN_AS` no está vacío (no se puede pasar la función `run_as_agent` a `timeout`), con stdout/stderr descartados: exit 0 → `healthy`, otro → `unhealthy`.
- `state`: subconjunto **allowlist** de `${AGENT_HOST_STATE_DIR}/state.json` construido con `jq` y validado por tipo: enteros ≥ 0 para `idle_seconds`, `hold_until`, `uptime_seconds`, `updated_at`; booleano para `pinned`; strings que cumplan `^[a-z0-9_.-]{1,32}$` para `decision`, `reason`, `runtime`. Campo inválido → `null`. Archivo ausente, corrupto o `jq` ausente → `"state": null`. **Nunca** incluye `runtime_signals`, `runtime_reasons`, `core_signals`, `last_activity`, `failures` ni contenido libre.
- `hold_until`: leído directamente de `${AGENT_HOST_STATE_DIR}/hold-until` (fuente autoritativa; refleja un hold recién escrito antes del siguiente tick); `^[0-9]+$` o `0`.
- `limits`: leídos con `read_kv` (no `source`) de `${AGENT_HOST_ETC}/idle.conf`, validados con `^[0-9]+$`; si faltan o son inválidos, los defaults del watcher (30/15/5/12).
- Sin `jq`: emitir el JSON con `printf` solo con los campos numéricos validados y `"state":null`.

### `hold <seconds>`

- Valida `^(0|[1-9][0-9]{0,5})$` y `<= 43200`; si no, exit 2 sin tocar archivos. Rechaza `-1`, `1e3`, `1.5`, `$(id)`, `' 1'`, `43201`, cadena vacía.
- `0` → `rm -f ${AGENT_HOST_STATE_DIR}/hold-until`; imprime `{"hold_until":0}`.
- Otro valor → `until = now + seconds`, escritura atómica con `write_state` (tmp + `mv`, igual que `common.sh`), `mkdir -p` del directorio; imprime `{"hold_until":<until>}`.
- No requiere `jq`.

### `stop`

Misma secuencia que el watcher al apagar (`agent-host-idle-check`), con poweroff diferido para que el comando SSM termine en `Success`:

1. Si `AGENT_HOST_DRY_RUN` es `1`/`true`: `log info` de cada paso, no ejecuta nada, imprime `{"stop":"dry_run"}`, exit 0.
2. Si `${AGENT_HOST_RUNTIME_DIR}/runtime/pre-stop.sh` es ejecutable: `run_with_timeout 60 .../pre-stop.sh || log warn ...` (un fallo o timeout **no** bloquea). Se ejecuta como root, igual que el watcher.
3. `systemctl stop agent-host-runtime 2>/dev/null || true`.
4. `sync`.
5. `systemd-run --on-active=5 --unit=agent-host-remote-poweroff systemctl poweroff`; si falla, `log warn` y `systemctl poweroff` directo (el comando SSM podría no reportar `Success`; aceptable).
6. Imprime `{"stop":"scheduled"}`, exit 0.

`instance_initiated_shutdown_behavior = "stop"` (verificado en `modules/host/compute.tf`) deja la instancia en `stopped`.

### Instalación en el host

Sin cambios de código: el bundle Terraform (`modules/host/bundle.tf`) empaqueta todo `host/`, `agent-host-fetch-bundle` y cloud-init hacen `chmod +x core/bin/*`. Si el host corre un bundle anterior, el documento SSM termina con exit 127 y la API lo traduce a `update_pending`.

### Fixture nueva

`tests/fixtures/bin/systemd-run`: bash, `set -euo pipefail`, agrega `systemd-run $*` a `FAKE_SYSTEMCTL_LOG` si está definido y sale con `${FAKE_SYSTEMD_RUN_RC:-0}`. Ejecutable.

## Fase 2 — Lambda `lambda/control/` (API)

Python 3.12, solo stdlib + `boto3`/`botocore` del runtime. Debe ejecutarse también con el `python3` local (3.12.10). Handler: `app.handler`. Los módulos se importan como `import auth`, `import ops` (el zip pone `lambda/control` en la raíz).

### Variables de entorno (sin secretos)

| Variable | Valor desde Terraform | Requerida |
| --- | --- | --- |
| `INSTANCE_ID` | `var.instance_id` | sí |
| `TOKEN_PARAM_NAME` | `/agent-host/control/token` | sí |
| `SESSION_KEY_PARAM_NAME` | `/agent-host/control/session_key` | sí |
| `DOC_STATUS`, `DOC_HOLD`, `DOC_STOP` | nombres de los 3 documentos | sí |
| `HOURLY_USD` | `var.instance_hourly_usd` | sí |
| `EBS_GB` | `var.ebs_gb` (root + data) | sí |
| `EBS_GB_MONTH_USD` | `var.ebs_gb_month_usd` (default 0.08, gp3 us-east-1) | sí |
| `MAX_UPTIME_HOURS` | `var.max_uptime_hours` | sí |
| `MAX_HOLD_HOURS` | `var.max_hold_hours` | sí |
| `SESSION_DAYS` | `var.session_days` | sí |
| `RUNTIME_LOCAL_PORTS` | `join(",", var.runtime_local_ports)` | no (vacío permitido) |
| `HOST_ALIAS` | `var.name` | sí |
| `AWS_REGION` | lo fija Lambda | — |

Valores numéricos inválidos o ausentes → `500 {"status":"misconfigured"}` en `/api/*` (los estáticos se siguen sirviendo).

### `auth.py`

- `COOKIE_NAME = "__Host-ahs"`, formato `v1.<exp_epoch>.<sig>` con `sig = base64url_sin_padding(HMAC-SHA256(session_key, "v1." + exp))`.
- `issue_cookie(now)`: `exp = now + SESSION_DAYS*86400`; devuelve `__Host-ahs=<valor>; Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=<SESSION_DAYS*86400>`.
- `expired_cookie()`: mismo nombre y atributos con `Max-Age=0`.
- `verify_cookie(value, key, now)`: 3 partes, versión `v1`, `exp` entero (`^[0-9]{1,12}$`), `now < exp <= now + SESSION_DAYS*86400 + 300`, firma comparada con `hmac.compare_digest`. Cualquier excepción → `False`.
- `check_token(presented, expected)`: `hmac.compare_digest(sha256(presented).digest(), sha256(expected).digest())` (no filtra longitud). `presented` debe ser `str` de 1..256 caracteres.
- `secret_usable(value)`: `False` si es `None`, vacío, `REPLACE_ME` (tras `strip`) o `len < 32`. Si el token o la clave no son utilizables, toda autenticación falla (`401`) y se registra `event=misconfigured`.
- Caché de secretos: dict por nombre con `(valor, t_monotonic)`, TTL 300 s, función `time.monotonic` inyectable (atributo de módulo) para los tests. Error de SSM → no autenticado (`401`) y `event=aws_error`, `code` de `ClientError` solamente.
- `csrf_ok(event)` para `POST`/`PUT`/`DELETE`: header `origin` exactamente igual a `"https://" + requestContext.domainName`; `content-type` cuyo tipo base (antes de `;`) sea `application/json`; header `x-agent-host` igual a `1`. Headers comparados en minúsculas.
- `parse_cookies(event)`: usa `event["cookies"]` (lista del payload 2.0 de Function URL) y, como respaldo, el header `cookie`.
- Espera fija tras un login fallido: `time.sleep(0.3)` mediante un atributo de módulo `_sleep` reemplazable en tests.

### `ops.py`

Clientes boto3 perezosos (`ec2`, `ssm`) con `region_name=AWS_REGION`.

- `describe()`: `ec2.describe_instances(InstanceIds=[INSTANCE_ID])` → `id`, `state`, `launch_time` (ISO), `uptime_seconds` (solo si `running`, desde `LaunchTime`), `pinned` (`Tags` `IdleShutdown == "disabled"`).
- `ssm_ping()`: `ssm.describe_instance_information(Filters=[{"Key":"InstanceIds","Values":[INSTANCE_ID]}])` → `PingStatus` o `"unknown"`; cualquier error → `"unknown"` (no rompe `/api/status`).
- `start()`: `ec2.start_instances(InstanceIds=[INSTANCE_ID])`.
- `stop_force()`: `ec2.stop_instances(InstanceIds=[INSTANCE_ID])` (sin `Force`).
- `set_pin(pinned)`: `ec2.create_tags(Resources=[INSTANCE_ID], Tags=[{"Key":"IdleShutdown","Value":"disabled" if pinned else "enabled"}])`. Nunca `delete_tags`.
- `send(doc, parameters=None)`: `ssm.send_command(InstanceIds=[INSTANCE_ID], DocumentName=doc, Parameters=parameters or {}, TimeoutSeconds=30)` → `CommandId`. Solo acepta `doc in {DOC_STATUS, DOC_HOLD, DOC_STOP}` (assert defensivo); nunca `AWS-RunShellScript`.
- `wait_result(command_id, deadline_s=10)`: sondea `ssm.get_command_invocation(CommandId=command_id, InstanceId=INSTANCE_ID)` cada 0,5 s (sleep inyectable) **solo con el `CommandId` recibido**; `InvocationDoesNotExist` se reintenta hasta el deadline; estados terminales `Success`, `Failed`, `Cancelled`, `TimedOut`, `Undeliverable`, `Terminated`. Devuelve `(status, response_code, stdout)` o `None` si vence el plazo. `stdout` se trunca a 4096 bytes antes de parsear.
- `parse_status(stdout)`: `json.loads` de la primera línea; conserva solo las claves de la allowlist del host con su tipo; cualquier otra clave se descarta; JSON inválido → `None`.

### `app.py`: router y respuestas

Reglas generales:

- Método y ruta: `requestContext.http.method` y `rawPath`. Ruta conocida con método no permitido → `405 {"status":"method_not_allowed"}`; ruta desconocida → `404 {"status":"not_found"}`.
- Todas las respuestas llevan los headers de seguridad: `content-security-policy: default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; connect-src 'self'; manifest-src 'self'; worker-src 'self'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'`, `strict-transport-security: max-age=31536000`, `x-content-type-options: nosniff`, `referrer-policy: no-referrer`, `x-frame-options: DENY`, `permissions-policy: camera=(), microphone=(), geolocation=()`. Ningún header `access-control-*`.
- `/api/*`: `content-type: application/json`, `cache-control: no-store`. Las cookies se emiten en la clave `cookies` (lista) de la respuesta del payload 2.0.
- Body: si `isBase64Encoded`, decodificar; > 1024 bytes o JSON que no sea objeto → `400 {"status":"bad_request"}`.
- Orden en `/api/*`: método/ruta → env (`500 misconfigured`) → CSRF en métodos mutantes (`403 {"status":"forbidden"}`) → sesión (`401`) → operación. **Sin cookie no se llama a SSM ni a EC2**; con cookie solo se lee la `session_key` (SSM `GetParameter`), nunca EC2 ni `SendCommand`, antes de validar.
- Errores AWS en operaciones → `502 {"status":"aws_error"}`, log con `code` únicamente.
- `APP_VERSION = "1"` en `app.py`; debe coincidir con `CACHE = "ah-v1"` de `sw.js` (lo verifica un test).

Endpoints:

| Método y ruta | Auth | Comportamiento |
| --- | --- | --- |
| `GET /`, `/index.html`, `/app.js`, `/app.css`, `/manifest.webmanifest`, `/sw.js`, `/icons/{icon-192,icon-512,maskable-512,apple-touch-icon-180}.png` | pública | Estáticos cargados del directorio `static/` en import a un dict de allowlist (nunca se construye una ruta de archivo desde la request). Content-types: `text/html; charset=utf-8`, `text/javascript; charset=utf-8`, `text/css; charset=utf-8`, `application/manifest+json`, `image/png` (`isBase64Encoded: true`). `cache-control: no-cache` para `/`, `/index.html` y `/sw.js`; `public, max-age=300` para el resto. |
| `POST /api/session` | CSRF | Body `{"token": str}`. Token válido y secretos utilizables → `204` + cookie; `event=login_ok`. Si no → espera ~300 ms, `401 {"status":"unauthorized"}`, `event=auth_failed`. |
| `DELETE /api/session` | CSRF | `204` + cookie expirada (no exige sesión válida). |
| `GET /api/status` | sesión | `200 {"instance":{"id","state","launch_time","uptime_seconds"},"ssm":{"ping"},"pinned":bool,"phase","cost":{"hourly_usd","session_usd","ebs_monthly_usd_estimate","pin_daily_usd"},"limits":{"max_uptime_hours","max_hold_hours"},"server_now"}`. `phase`: `pending`→`starting`; `running`+ping≠`Online`→`booting`; `running`+`Online`→`runtime_starting`; `stopping`/`shutting-down`→`stopping`; `stopped`→`stopped`; resto→`unknown`. `session_usd = round(uptime_h*HOURLY_USD, 4)`; `ebs_monthly_usd_estimate = EBS_GB*EBS_GB_MONTH_USD`; `pin_daily_usd = HOURLY_USD*24`. Solo `DescribeInstances` + `DescribeInstanceInformation`. |
| `GET /api/host` | sesión | Si no `running`+`Online` → `409 {"status":"host_unavailable"}`. Caché en memoria 10 s. Envía `DOC_STATUS`, espera ≤ 10 s. Vence → `504 {"status":"probe_timeout"}`. `ResponseCode == 127` → `200 {"health":"update_pending"}`. Otro fallo o salida inválida → `502 {"status":"host_error"}`. Éxito → `200 {"health","idle":{"seconds","limit_seconds","remaining_seconds","reason","decision","updated_at"},"hold_until","max_uptime_remaining_seconds","shutdown_estimate_seconds","host_now"}` con las fórmulas de abajo. |
| `POST /api/start` | sesión+CSRF | `stopped` → `StartInstances`, `202 {"state":"pending"}`. `pending`/`running` → `200 {"state":...}` sin llamar a `StartInstances`. `stopping` → `409 {"status":"stopping"}`. |
| `POST /api/stop` | sesión+CSRF | Body `{"force": bool}` (default `false`; no booleano → `400`). `stopped`/`stopping` → `200 {"state":...}`. `force=false`: requiere `running`+`Online`, si no `409 {"status":"ssm_offline","hint":"force"}`; envía `DOC_STOP` y responde `202 {"mode":"graceful","state":"running"}` sin esperar; nunca llama a `StopInstances`. `force=true` → `StopInstances` y `202 {"mode":"force"}`. |
| `POST /api/hold` | sesión+CSRF | Body `{"seconds": int}`; rechaza `bool`, floats, strings, negativos y `> MAX_HOLD_HOURS*3600` → `400`. Requiere `running`+`Online`, si no `409 {"status":"host_unavailable"}`. Envía `DOC_HOLD` con `Parameters={"seconds":[str(seconds)]}`, espera ≤ 10 s y devuelve `200 {"hold_until":N}`; timeout `504`; 127 → `409 {"status":"update_pending"}`. Invalida la caché de `/api/host`. |
| `PUT /api/pin` | sesión+CSRF | Body `{"pinned": bool}`; no booleano → `400`. `CreateTags` y `200 {"pinned":bool}`. Funciona con la instancia detenida. |
| `GET /api/connect` | sesión | `200 {"ssm_session","port_forward":[...],"ssh_config"}` construidos desde env: `aws ssm start-session --target <id> --region <r>`; por cada puerto `aws ssm start-session --target <id> --region <r> --document-name AWS-StartPortForwardingSession --parameters '{"portNumber":["P"],"localPortNumber":["P"]}'`; snippet SSH igual al output `ssh_config_snippet` de `modules/host`. Sin pairing. |

Fórmulas de `/api/host` (`elapsed = max(0, host_now - updated_at)`):

- `idle.seconds = idle_seconds + elapsed` (o `null` sin `state`).
- `idle.limit_seconds = idle_limit_min*60`.
- `idle.remaining_seconds = null` si `pinned`; si no `max(0, limit - idle.seconds, boot_time + boot_grace_min*60 - host_now, hold_until - host_now)`.
- `max_uptime_remaining_seconds = null` si `max_uptime_hours == 0` o `pinned`; si no `max(0, max_uptime_hours*3600 - (host_now - boot_time))`.
- `shutdown_estimate_seconds = min` de los dos anteriores no nulos (o `null`).

### Log de auditoría

Una línea JSON por request en stdout con allowlist estricta de claves: `event` (`request`, `login_ok`, `auth_failed`, `action`, `aws_error`, `misconfigured`), `action` (`start`, `stop`, `stop_force`, `hold`, `pin`, `status`, `host`, `connect`, `login`, `logout`, `static`), `result`, `http_status`, `duration_ms`, `source_ip` (`requestContext.http.sourceIp`), `request_id`, y opcionalmente `hold_seconds`, `pinned`, `code`. Función `log(**fields)` que descarta cualquier clave fuera de la allowlist. **Nunca** headers, cookies, body, query string, token, `session_key`, salida de SSM ni mensajes de excepción.

## Fase 3 — PWA (`lambda/control/static/`)

- `index.html`: sin `<script>` inline, sin atributos `style=` ni `on*=`, sin recursos externos (sin `http://`/`https://` en `src`/`href`). Incluye `<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">`, `<link rel="manifest" href="/manifest.webmanifest">`, `<link rel="apple-touch-icon" href="/icons/apple-touch-icon-180.png">`, `<meta name="apple-mobile-web-app-capable" content="yes">`, `<meta name="mobile-web-app-capable" content="yes">`, `apple-mobile-web-app-status-bar-style`, `apple-mobile-web-app-title` ("Agent Host"), `theme-color`, `<link rel="stylesheet" href="/app.css">`, `<script src="/app.js" defer></script>`. Secciones (ocultas/visibles por clase): login, inicio/estado, hold, pin, conexión, ajustes. Texto en español.
- `app.js`: vanilla, sin dependencias. Solo `textContent`/`createElement` (sin `innerHTML`, `outerHTML`, `insertAdjacentHTML`, `document.write`, `eval`, `new Function`). `fetch` con `credentials: "same-origin"`, `content-type: application/json` y `X-Agent-Host: 1`. Sin `localStorage`/`sessionStorage`/`indexedDB`. El input del token se vacía tras el envío.
  - Polling solo con `document.visibilityState === "visible"`: `/api/status` cada 5 s; `/api/host` cada 15 s cuando `phase == runtime_starting`. Backoff exponencial ante errores (5 → 10 → 20 → 60 s máx.) e indicador "Sin conexión". `401` → pantalla de login.
  - Fases mostradas: `Apagada`, `Encendiendo (EC2)`, `Arrancando sistema (SSM)`, `Iniciando runtime`, `Lista` (derivada: `runtime_starting` + `health == healthy`), `Apagando`, `Error`, `Desconocido`. Botón principal Encender/Apagar según estado, deshabilitado en transiciones. Si tras Encender pasan 10 min sin "Lista", mostrar error con sugerencias (SSM, `make provision`, `update_pending`, `make status`).
  - Apagar: confirmación; si `409 ssm_offline`, ofrecer "Apagado forzado" con segunda confirmación.
  - Hold: chips 30m/1h/2h/4h, campo horas+minutos acotado a `limits.max_hold_hours`, "Quitar hold" (`seconds: 0`), aviso fijo "El hold no evita el apagado por max uptime (N h)".
  - Pin: interruptor con `confirm` que muestra "La máquina no se apagará sola ni por max uptime. Costo ≈ $X/día" (de `cost.pin_daily_usd`); banner persistente si `pinned`.
  - Conexión: comandos de `/api/connect` con botón copiar (`navigator.clipboard.writeText`).
  - Ajustes: "Cerrar sesión en este dispositivo" (`DELETE /api/session`), versión, última sincronización.
  - Hash `#start` (shortcut de Android): muestra confirmación antes de llamar a `/api/start`. **Ningún GET muta estado.**
  - Registro del SW: `navigator.serviceWorker.register("/sw.js", {scope: "/"})`.
- `app.css`: mobile-first, márgenes con `env(safe-area-inset-*)`, sin `@import` externo.
- `manifest.webmanifest`: JSON con `id: "/"`, `start_url: "/"`, `scope: "/"`, `display: "standalone"`, `orientation: "portrait"`, `name: "Agent Host"`, `short_name: "Agent Host"`, `theme_color`, `background_color`, íconos `icon-192.png` (192x192, `any`), `icon-512.png` (512x512, `any`), `maskable-512.png` (512x512, `maskable`), `shortcuts: [{"name":"Encender","url":"/#start","icons":[{"src":"/icons/icon-192.png","sizes":"192x192"}]}]`.
- `sw.js`: `const CACHE = "ah-v1";` precache solo de la lista de estáticos; `install` → precache + `skipWaiting`; `activate` → borra cachés distintos de `CACHE` + `clients.claim`; `fetch`: si la URL es de otro origen o el path empieza con `/api/` → no interceptar (network-only); si es GET de un estático listado → cache-first; nunca cachea respuestas de `/api/`. Sin push.
- Íconos: `scripts/gen-control-icons.py` (stdlib: `zlib`, `struct`, `argparse`), determinista, escribe en `--out` (default `lambda/control/static/icons`) los 4 PNG RGBA de 8 bits: fondo sólido, símbolo simple (anillo de encendido) centrado; la versión maskable mantiene el símbolo dentro del 80 % central. Se commitean los PNG generados. Al actualizar el diseño hay que subir `APP_VERSION`/`CACHE`.

## Fase 4 — Terraform

### `modules/control_app/versions.tf`

Igual a `modules/remote_start/versions.tf` (`required_version = "~> 1.11"`, `aws ~> 6.0`, `archive ~> 2.7`).

### `modules/control_app/variables.tf`

| Variable | Tipo / default | Validación |
| --- | --- | --- |
| `name` | string | — |
| `region` | string | — |
| `instance_id` | string | — |
| `instance_arn` | string | — |
| `kms_key_arn` | string | — |
| `instance_hourly_usd` | number | `>= 0` |
| `ebs_gb` | number | `> 0` |
| `ebs_gb_month_usd` | number, `0.08` | `>= 0` |
| `max_uptime_hours` | number | `>= 0` |
| `max_hold_hours` | number, `12` | entero, `1..12` |
| `session_days` | number, `30` | entero, `1..90` |
| `paused` | bool, `false` | — |
| `runtime_local_ports` | list(string), `[]` | cada uno `^[0-9]{1,5}$` |
| `tags` | map(string), `{}` | — |

Locals: `token_param_name = "/agent-host/control/token"`, `session_key_param_name = "/agent-host/control/session_key"`, `function_name = "${var.name}-control"`, ARNs de parámetros construidos como en `remote_start` (`arn:aws:ssm:${var.region}:${account}:parameter${name}`), `remote_bin = "/opt/agent-host/core/bin/agent-host-remote"`.

### `modules/control_app/main.tf`

- `data "aws_caller_identity" "current" {}`.
- `data "archive_file" "control"`: `type = "zip"`, `source_dir = "${path.module}/../../lambda/control"`, `output_path = "${path.module}/.terraform/agent-host-control.zip"`, `excludes = ["README.md", "__pycache__", "**/__pycache__/**", "**/*.pyc"]`.
- `aws_cloudwatch_log_group.control`: `name = "/aws/lambda/${var.name}-control"`, `retention_in_days = 14`, `kms_key_id = "alias/aws/logs"`, `#checkov:skip=CKV_AWS_338:14-day retention is an intentional cost control`.
- `aws_lambda_function.control` (con los mismos skips justificados que `remote_start`: `#trivy:ignore:AVD-AWS-0066`, `CKV_AWS_50`, `CKV_AWS_116`, `CKV_AWS_117`, `CKV_AWS_272`, `CKV_AWS_301` con texto "the handler enforces the session cookie"): `function_name = local.function_name`, `role = aws_iam_role.control.arn`, `runtime = "python3.12"`, `handler = "app.handler"`, `architectures = ["arm64"]`, `memory_size = 256`, `timeout = 15`, `reserved_concurrent_executions = var.paused ? 0 : 2`, `kms_key_arn = var.kms_key_arn`, `filename`/`source_code_hash` del archive, `environment.variables` de la tabla de Fase 2, `depends_on = [log group, role policy]`, `lifecycle { prevent_destroy = true }`.
- `aws_lambda_function_url.control`: `authorization_type = "NONE"`, `invoke_mode = "BUFFERED"`, **sin bloque `cors`**, `#checkov:skip=CKV_AWS_258:AuthType NONE is by design; the handler enforces the session cookie`, `lifecycle { prevent_destroy = true }`.
- `aws_lambda_permission.url`: `statement_id = "AllowFunctionUrl"`, `action = "lambda:InvokeFunctionUrl"`, `principal = "*"`, `function_url_auth_type = "NONE"`, skip `CKV_AWS_301` justificado.
- `aws_lambda_permission.url_invoke`: `statement_id = "AllowInvokeViaFunctionUrl"`, `action = "lambda:InvokeFunction"`, `principal = "*"`, `invoked_via_function_url = true`, skip `CKV_AWS_301` justificado.

### `modules/control_app/ssm.tf`

Parámetros (ambos con `type = "SecureString"`, `value = "REPLACE_ME"`, `key_id = var.kms_key_arn`, `tags = var.tags`, `lifecycle { ignore_changes = [value]  prevent_destroy = true }`):

- `aws_ssm_parameter.token` → `/agent-host/control/token`.
- `aws_ssm_parameter.session_key` → `/agent-host/control/session_key`.

Documentos (todos `document_type = "Command"`, `document_format = "JSON"`, `target_type = "/AWS::EC2::Instance"`, sin `permissions` (privados), `tags = var.tags`, `content = jsonencode({...})` con `schemaVersion = "2.2"`):

- `aws_ssm_document.remote_status`, `name = "${var.name}-RemoteStatus"`: sin parámetros; `mainSteps = [{ action = "aws:runShellScript", name = "status", inputs = { timeoutSeconds = "20", runCommand = ["${local.remote_bin} status"] } }]`.
- `aws_ssm_document.remote_hold`, `name = "${var.name}-RemoteHold"`: `parameters = { seconds = { type = "String", description = "Hold seconds; 0 clears", allowedPattern = "^(0|[1-9][0-9]{0,4})$" } }`; `runCommand = ["${local.remote_bin} hold '{{ seconds }}'"]`, `timeoutSeconds = "20"`.
- `aws_ssm_document.remote_stop`, `name = "${var.name}-RemoteStop"`: sin parámetros; `runCommand = ["${local.remote_bin} stop"]`, `timeoutSeconds = "90"`.

### `modules/control_app/iam.tf` (política exacta)

`aws_iam_role.control` (`name = "${var.name}-control"`, trust `lambda.amazonaws.com` con `sts:AssumeRole`), `aws_iam_role_policy.control` (`name = "${var.name}-control"`) con este documento:

```hcl
data "aws_iam_policy_document" "control" {
  statement {
    sid       = "StartStopInstance"
    actions   = ["ec2:StartInstances", "ec2:StopInstances"]
    resources = [var.instance_arn]
  }

  # Describe* calls do not support resource-level permissions.
  statement {
    sid       = "DescribeInstance"
    actions   = ["ec2:DescribeInstances", "ssm:DescribeInstanceInformation"]
    resources = ["*"]
  }

  statement {
    sid       = "PinTagOnly"
    actions   = ["ec2:CreateTags"]
    resources = [var.instance_arn]
    condition {
      test     = "ForAllValues:StringEquals"
      variable = "aws:TagKeys"
      values   = ["IdleShutdown"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/IdleShutdown"
      values   = ["enabled", "disabled"]
    }
  }

  statement {
    sid     = "SendFixedDocuments"
    actions = ["ssm:SendCommand"]
    resources = [
      var.instance_arn,
      aws_ssm_document.remote_status.arn,
      aws_ssm_document.remote_hold.arn,
      aws_ssm_document.remote_stop.arn,
    ]
  }

  # GetCommandInvocation has no resource-level permissions; the handler only
  # reads CommandIds it created in the same invocation.
  statement {
    sid       = "ReadOwnCommandResult"
    actions   = ["ssm:GetCommandInvocation"]
    resources = ["*"]
  }

  statement {
    sid       = "ReadControlSecrets"
    actions   = ["ssm:GetParameter"]
    resources = [local.token_param_arn, local.session_key_param_arn]
  }

  statement {
    sid       = "DecryptViaSsm"
    actions   = ["kms:Decrypt"]
    resources = [var.kms_key_arn]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ssm.${var.region}.amazonaws.com"]
    }
  }

  statement {
    sid       = "DecryptEnvironment"
    actions   = ["kms:Decrypt"]
    resources = [var.kms_key_arn]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["lambda.${var.region}.amazonaws.com"]
    }
  }

  # StartInstances with CMK-encrypted volumes may require a grant from the
  # caller. Confirm in the human acceptance; remove if not needed.
  statement {
    sid       = "StartEncryptedVolumes"
    actions   = ["kms:CreateGrant"]
    resources = [var.kms_key_arn]
    condition {
      test     = "Bool"
      variable = "kms:GrantIsForAWSResource"
      values   = ["true"]
    }
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["ec2.${var.region}.amazonaws.com"]
    }
  }

  statement {
    sid       = "Logs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.control.arn}:*"]
  }
}
```

No incluye `ec2:TerminateInstances`, `ec2:DeleteTags`, `ssm:PutParameter`, `ssm:GetParameters*` amplios, `AWS-RunShellScript`, `iam:*`, `lambda:*` ni `sns:*`.

Si `checkov`/`trivy`/`tflint` marcan los `"*"` de `DescribeInstance` o `ReadOwnCommandResult` (p. ej. `CKV_AWS_356`, `CKV_AWS_111`, `AVD-AWS-0057`), se permite **solo** un skip en ese statement con la justificación "no resource-level permissions", siguiendo el patrón de `modules/host/iam.tf`. Cualquier otro hallazgo se corrige o se emite `BLOCKED — QUESTIONS:`; no se relajan controles para pasar la comprobación.

### `modules/control_app/observability.tf`

- `aws_cloudwatch_log_metric_filter.auth_failed`: `name = "${var.name}-control-auth-failed"`, `log_group_name = aws_cloudwatch_log_group.control.name`, `pattern = "{ $.event = \"auth_failed\" }"`, `metric_transformation { name = "ControlAuthFailures", namespace = "AgentHost", value = "1" }` sin `default_value`.
- `aws_cloudwatch_metric_alarm.auth_failed`: `alarm_name = "${var.name}-control-auth-failed"`, `namespace = "AgentHost"`, `metric_name = "ControlAuthFailures"`, `statistic = "Sum"`, `period = 300`, `evaluation_periods = 1`, `threshold = 10`, `comparison_operator = "GreaterThanOrEqualToThreshold"`, `treat_missing_data = "notBreaching"`, **sin `alarm_actions`** (decisión 5; comentario que remite al seguimiento SNS).

### `modules/control_app/outputs.tf`

- `function_url` (`sensitive = true`), `function_arn`, `function_name`, `token_param_name`, `session_key_param_name`.

### `modules/host/iam.tf`

Agregar al final de `data "aws_iam_policy_document" "host"`:

```hcl
  # The control app secrets must never be readable from the host, even through
  # AmazonSSMManagedInstanceCore (ssm:GetParameter on *).
  statement {
    sid    = "DenyControlAppSecrets"
    effect = "Deny"
    actions = [
      "ssm:GetParameter",
      "ssm:GetParameters",
      "ssm:GetParametersByPath",
      "ssm:GetParameterHistory",
    ]
    resources = [
      "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/agent-host/control",
      "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/agent-host/control/*",
    ]
  }
```

Incondicional (inocuo si la app está desactivada). Sin cambios en el resto del módulo.

### `envs/prod`

- `variables.tf`: `enable_control_app` (bool, `false`, "Create the phone control app (Lambda, Function URL, SSM documents and secrets)."), `control_app_paused` (bool, `false`, kill switch), `control_app_session_days` (number, `30`, validación entero 1..90), `control_app_max_hold_hours` (number, `12`, validación entero 1..12).
- `main.tf`:

```hcl
module "control_app" {
  source = "../../modules/control_app"
  count  = var.enable_control_app ? 1 : 0

  name                = var.name
  region              = var.region
  instance_id         = module.host.instance_id
  instance_arn        = module.host.instance_arn
  kms_key_arn         = data.aws_kms_alias.agent_host.target_key_arn
  instance_hourly_usd = var.instance_hourly_usd
  ebs_gb              = var.root_volume_gb + var.data_volume_gb
  max_uptime_hours    = var.max_uptime_hours
  max_hold_hours      = var.control_app_max_hold_hours
  session_days        = var.control_app_session_days
  paused              = var.control_app_paused
  runtime_local_ports = module.host.runtime_local_ports
  tags                = local.common_tags
}
```

- `outputs.tf`: `control_app_url` (`try(module.control_app[0].function_url, null)`, `sensitive = true`), `control_app_token_param`, `control_app_session_key_param` (`try(..., null)`).
- `terraform.tfvars`: agregar `enable_control_app = false` (sin otros cambios).

## Fase 5 — Documentación

- `docs/control-app.md` (nuevo, en inglés por consistencia con el resto de `docs/`): arquitectura (diagrama de la issue ajustado: alarma sin SNS), activación (`enable_control_app = true` con plan revisado: solo creaciones salvo el replace esperado del objeto de bundle), fijar secretos con `aws ssm put-parameter --overwrite --type SecureString --key-id alias/agent-host --name /agent-host/control/token --value "$(openssl rand -hex 32)"` y lo mismo para `session_key`, `make provision` para publicar `agent-host-remote`, obtener la URL con `terraform -chdir=envs/prod output -raw control_app_url`, instalación iOS (Safari → Compartir → Agregar a inicio → abrir desde el ícono → vincular; almacén de cookies separado) y Android (Chrome → Instalar app), rotación/revocación (rotar `session_key` cierra todas las sesiones en ≤ 5 min; rotar token afecta solo nuevas vinculaciones; teléfono perdido → rotar ambos), kill switch (`control_app_paused = true` → `429`), revocación sin apply (`REPLACE_ME`), troubleshooting (`401` con token correcto → secretos sin fijar, ver `event=misconfigured`; `403`; `409`; `429`; `502`; `504`; `update_pending` → `make provision`), costos y advertencia de pin, cuota de concurrencia (verificar `aws lambda get-account-settings` antes del apply), riesgo residual de `GetCommandInvocation` sobre `*`, y el desmontaje (requiere intervención humana por `prevent_destroy`).
- `lambda/control/README.md`: contrato de la API (tabla de endpoints, códigos, env, cookies, CSRF, log allowlist) y "Local checks".
- `modules/control_app/README.md`: recursos, variables, outputs, IAM y blast radius resumidos.
- `docs/remote-start.md`: un párrafo al inicio: la PWA (`docs/control-app.md`) es la vía recomendada; `agent-host-start` mantiene su contrato start-only.
- `docs/operations.md` (mínimo, para no chocar con #10): (a) en "### Pin", reemplazar solo la frase "is not available through the remote-start Lambda" por "is not available through the remote-start Lambda; the phone control app (`docs/control-app.md`) can pin and hold"; (b) en "## Secrets", añadir `/agent-host/control/*` a la lista de placeholders con remisión a `docs/control-app.md`. Nada más.
- `README.md`: una línea en "## Operación" enlazando `docs/control-app.md`.
- `tests/README.md`: añadir `tests/core/remote.bats`, `tests/static/control-app.bats` (+ `control_handler_test.py`) y la fixture `systemd-run`.

## Pruebas

Herméticas: sin AWS, red ni root. Ejecutadas por `make check` vía `bats -r tests`.

### `tests/core/remote.bats`

Setup como `tests/core/idle-check.bats` (tmpdir con `AGENT_HOST_ETC`, `AGENT_HOST_STATE_DIR`, `AGENT_HOST_RUNTIME_DIR/runtime` con `tests/fixtures/runtime-fake/*`, `AGENT_HOST_RUN_AS=""`, `AGENT_HOST_NOW`, `AGENT_HOST_BOOT_TIME`, `PATH` con `$TMPDIR_TEST/bin:tests/fixtures/bin`). Casos:

1. `status` con `state.json` completo (incluye `runtime_signals`, `core_signals`, `last_activity`): JSON válido (`jq -e`), < 2048 bytes, claves top-level exactamente `v,now,boot_time,health,state,hold_until,limits`, `state` solo con las 8 claves allowlist, sin `runtime_signals`.
2. `status` con `FAKE_HEALTH_RC=0` → `healthy`; `=1` → `unhealthy`; sin `health.sh` → `missing`.
3. `status` sin `state.json` y con `state.json` corrupto → `state: null`, exit 0.
4. `status` con un string malicioso en `reason` (p. ej. `"$(id)"` o 100 caracteres) → ese campo `null`.
5. `status` lee `limits` de `idle.conf` y usa defaults sin archivo.
6. `hold 3600` → `hold-until == NOW+3600`, salida `{"hold_until":...}`; `hold 0` borra el archivo.
7. `hold` rechaza con exit 2 y sin crear archivo: `-1`, `1e3`, `1.5`, `'$(id)'`, `43201`, `''`, `3600 extra`.
8. `hold 43200` aceptado (límite).
9. `stop` con `AGENT_HOST_DRY_RUN=1`: exit 0, sin escrituras en los logs falsos.
10. `stop` con `AGENT_HOST_DRY_RUN=0`, `FAKE_PRE_STOP_LOG` y `FAKE_SYSTEMCTL_LOG` apuntando al mismo archivo y un `sync` falso en `$TMPDIR_TEST/bin` que también escribe allí: orden exacto `pre-stop`, `stop agent-host-runtime`, `sync`, `systemd-run --on-active=5 ... systemctl poweroff`.
11. `stop` con pre-stop fallido (pre-stop falso en tmp que sale 1) o `timeout` falso que devuelve 124: continúa y programa el poweroff.
12. `stop` con `FAKE_SYSTEMD_RUN_RC=1` → registra `poweroff` directo.
13. Subcomando desconocido y sin argumentos → exit 2.

### `tests/static/control_handler_test.py`

Unittest al estilo de `start_handler_test.py`: `sys.dont_write_bytecode = True` antes de cualquier import; boto3/botocore falsos en `sys.modules` (`ClientError` con `response["Error"]["Code"]`); `sys.path.insert(0, lambda/control)`; env completo; `FakeSSM` (get_parameter por nombre con valores configurables de ≥ 32 caracteres, describe_instance_information, send_command que registra `DocumentName`/`Parameters` y devuelve ids, get_command_invocation con secuencia configurable) y `FakeEC2` (describe con estado/tags configurables, start/stop/create_tags registrados, delete_tags que falla el test si se llama). `time.sleep`/`_sleep` y `monotonic` reemplazados. Captura de stdout con `contextlib.redirect_stdout`. Casos mínimos:

1. Cada `/api/*` protegida sin cookie → `401` y **cero** llamadas a EC2/SSM (ni `client("ec2")`).
2. Cookie alterada, expirada, con versión `v2`, con `exp` no numérico o más allá del máximo → `401` y sin EC2/SendCommand.
3. Login correcto → `204`, `cookies[0]` empieza con `__Host-ahs=v1.` y contiene `Path=/`, `Secure`, `HttpOnly`, `SameSite=Strict`, `Max-Age=2592000`; la cookie emitida autentica `GET /api/status`.
4. Login con token incorrecto → `401`, `_sleep` llamado con ~0.3, log `auth_failed`.
5. Token `REPLACE_ME`, vacío o de 31 caracteres → login siempre `401` (aun enviando `REPLACE_ME`) y log `misconfigured`; `session_key` placeholder → cookies válidas en forma no autentican.
6. CSRF en cada método mutante (incluido `POST /api/session`): sin `Origin`, `Origin` distinto, sin `x-agent-host`, `content-type: text/plain` → `403` sin llamadas AWS.
7. `405` (p. ej. `PATCH /api/status`, `POST /`) y `404` (`/etc/passwd`, `/../app.py`, `/icons/x.png`).
8. Env ausente → `500 misconfigured` en `/api/*`.
9. Start: `stopped` → `StartInstances` + `202`; `running` → `200` sin `StartInstances`; `stopping` → `409`.
10. Stop ordenado: `SendCommand` con `DocumentName == DOC_STOP` y nunca `StopInstances`; SSM `ConnectionLost` → `409 ssm_offline`; `force: true` → `StopInstances(InstanceIds=["i-test"])` sin `Force`; `force: "yes"` → `400`; `stopped` → `200`.
11. Hold: rechaza `-1`, `1.5`, `"3600"`, `true`, `"1;rm -rf /"`, `43201` (con `MAX_HOLD_HOURS=12`) con `400` y sin `SendCommand`; `3600` envía `Parameters={"seconds":["3600"]}` a `DOC_HOLD`; `0` limpia; timeout → `504`; `ResponseCode 127` → `409 update_pending`.
12. Pin: `{"pinned":true}` → `create_tags` con `[{"Key":"IdleShutdown","Value":"disabled"}]`; `false` → `enabled`; `"on"` → `400`.
13. `/api/host`: `GetCommandInvocation` solo con el `CommandId` devuelto por `send_command` (verificado en todas las llamadas); `InvocationDoesNotExist` reintenta; timeout → `504`; 127 → `update_pending`; salida con claves extra (`runtime_signals`, `secret`) → descartadas; JSON inválido → `502`; fórmulas de `remaining_seconds`, `max_uptime_remaining_seconds` y pin (`null`); segunda llamada dentro de 10 s usa caché (un solo `send_command`); no `running`/no `Online` → `409`.
14. `/api/status`: mapeo de fases (`pending`, `running`+`Inactive`, `running`+`Online`, `stopping`, `stopped`, `terminated`), costos, `pinned` desde tag; fallo de `describe_instance_information` → `ping: unknown`; `ClientError` en EC2 → `502`.
15. `/api/connect`: contiene instance id, región, puerto `6767` cuando `RUNTIME_LOCAL_PORTS=6767`, y no contiene `pair`.
16. Logs: tras login correcto, fallido y una acción, la salida capturada no contiene el token, la `session_key`, el valor de la cookie ni el body; cada línea es JSON con claves ⊆ allowlist.
17. TTL de secretos: dentro de 300 s un solo `get_parameter` por nombre; tras avanzar el reloj 301 s, se relee (rotación efectiva).
18. Estáticos: `/` → `text/html`, `/sw.js` → `cache-control: no-cache`, PNG con `isBase64Encoded`, y todos los headers de seguridad presentes en estáticos y `/api/*`; `/api/*` con `cache-control: no-store`; ninguna respuesta con `access-control-*`.

### `tests/static/control-app.bats`

1. `PYTHONDONTWRITEBYTECODE=1 python3 tests/static/control_handler_test.py` termina con 0, y después no existe `lambda/control/__pycache__`.
2. `python3 -m py_compile` no se usa (generaría bytecode); en su lugar `python3 -c "import ast,sys; [ast.parse(open(f).read()) for f in sys.argv[1:]]" lambda/control/*.py`.
3. `modules/control_app` y `lambda/control/*.py` no contienen `AWS-RunShellScript`, `TerminateInstances`, `DeleteTags`/`delete_tags`; `modules/control_app` no contiene `cors` ni `ingress` (con `--exclude-dir=.terraform`).
4. `modules/control_app/iam.tf` contiene `aws:TagKeys`, `aws:RequestTag/IdleShutdown`, `ssm:SendCommand` y las tres referencias `aws_ssm_document.remote_*.arn`.
5. `modules/control_app/main.tf` contiene `reserved_concurrent_executions`, `authorization_type *= *"NONE"`, `AllowFunctionUrl`, `AllowInvokeViaFunctionUrl`, `invoked_via_function_url *= *true` y al menos dos `prevent_destroy *= *true`.
6. `modules/control_app/ssm.tf` contiene dos `SecureString`, `REPLACE_ME`, `ignore_changes`, `prevent_destroy *= *true`, `allowedPattern` y no contiene `permissions`.
7. `modules/host/iam.tf` contiene `DenyControlAppSecrets` y `parameter/agent-host/control`.
8. `envs/prod/variables.tf`: `enable_control_app` con `default = false`; `envs/prod/terraform.tfvars`: `enable_control_app = false`.
9. `lambda/control/auth.py` usa `hmac.compare_digest` y `__Host-`.
10. `index.html`: sin `<script>` sin `src`, sin `style=`, sin `on[a-z]+=`, sin `http://`/`https://`; contiene `apple-touch-icon` y `rel="manifest"`.
11. `app.js` no contiene `innerHTML`, `outerHTML`, `insertAdjacentHTML`, `eval(`, `localStorage`, `sessionStorage`, `indexedDB`, `http://`, `https://`.
12. `manifest.webmanifest` es JSON válido (`jq -e`) con `display == "standalone"`, `start_url`, `scope`, `id`, íconos 192/512 `any` y 512 `maskable`, y shortcut `/#start`.
13. Cada PNG existe y su IHDR (bytes 16–24, leídos con `python3`) coincide con el tamaño declarado (192, 512, 512, 180).
14. `python3 scripts/gen-control-icons.py --out "$tmp"` produce archivos idénticos (`cmp`) a los commiteados.
15. `sw.js` contiene `/api/` (exclusión) y su `CACHE` coincide con `APP_VERSION` de `app.py`.
16. `tests/static/remote-start.bats`, `lambda/start.py` y `modules/remote_start` no cambian (se comprueba con el gate: ese bats sigue pasando; no añadir un test que dependa de git diff).

### Gates

- `make check` en cada commit; `make check-strict` verde en el HEAD final (terraform fmt/init -backend=false/validate de todos los directorios con `.tf` incluido `modules/control_app`, tflint, trivy, checkov, shellcheck, shfmt, bats, check-codex, gitleaks). Si algún directorio genera `.terraform.lock.hcl` nuevo en `modules/control_app`, no commitearlo (los demás módulos no lo tienen).
- `terraform -chdir=envs/prod validate` con `enable_control_app` en ambos valores: el coder puede verificar `true` localmente con una copia temporal de tfvars fuera del repo o `-var` en `terraform validate`/`console` (sin backend, sin plan contra AWS). No ejecutar `terraform plan` contra la cuenta.

## IAM, SG, secretos y blast radius

| Superficie | Cambio | Peor caso si se compromete la sesión o el código | Mitigación |
| --- | --- | --- | --- |
| Rol `agent-host-control` | Nuevo | Start/stop de **una** instancia; tag `IdleShutdown` con 2 valores; 3 documentos fijos; leer 2 parámetros propios; leer resultados de cualquier comando SSM de la cuenta (`GetCommandInvocation` sobre `*`) | Statements de la sección IAM; el código solo consulta `CommandId` propios; riesgo residual documentado |
| Start | Nuevo vía app | Costo por encendidos repetidos | Watcher (`boot_grace` + idle), max uptime 12 h, budget existente |
| Stop ordenado/forzado | Nuevo | Interrumpir trabajo en curso (DoS de productividad). Sin pérdida de EBS: sin `TerminateInstances`, `disable_api_termination = true` | Confirmación UI, log de auditoría, alarma de fallos de auth |
| Hold | Nuevo vía app | Mantener encendida hasta 12 h por llamada (max uptime 12 h manda igual) | Tope en API, patrón SSM y host |
| Pin | Nuevo vía app | **Mayor riesgo de costo**: desactiva idle y max uptime; m7g.large ≈ $1,97/día ≈ $59/mes, por encima del budget de $40 | Confirmación con costo/día, banner, budget existente; seguimiento opcional de pin con expiración |
| SendCommand | Nuevo | Solo 3 documentos con línea fija; único input es el entero de hold. Sin `AWS-RunShellScript`: no hay RCE root aunque se comprometa la Lambda | IAM por ARN, `allowedPattern`, revalidación en host, tests estáticos |
| Rol del host | `Deny` nuevo | Reduce privilegios (no amplía) | Test estático |
| Secretos | 2 SecureString con la CMK | Placeholder `REPLACE_ME` en state (no sensible); valores reales nunca en repo/tfvars/state/logs/env | `ignore_changes`, `prevent_destroy`, fail closed, log allowlist, Deny del host |
| Function URL pública | Nueva | Sin sesión solo sirve estáticos sin datos | Cookie HMAC, CSRF, concurrencia 2, kill switch, output `sensitive` |
| SG / red | **Ninguno** | — | La Lambda no está en VPC; sin ingress, NAT, EIP, ALB ni CloudFront |
| KMS | `kms:CreateGrant` condicionado a recursos AWS vía EC2 | Crear grants para EBS al arrancar | Condiciones `GrantIsForAWSResource` y `ViaService`; retirar si la aceptación muestra que no hace falta |

## Costos y apagado

| Concepto | Estimación mensual (~50 sesiones, ~5.000 requests) |
| --- | --- |
| Lambda arm64 256 MB (~300 ms) | ≈ $0,00–0,01 |
| Function URL | $0 |
| SSM Run Command (instancia administrada) y documentos | $0 |
| 2 parámetros standard; KMS (CMK existente) | $0; llamadas KMS ≈ $0,00x |
| CloudWatch Logs (~5 MB, 14 días) | ≈ $0,01 |
| Alarma `auth_failed` | $0,10 |
| Métrica del metric filter | $0 sin fallos; ≤ $0,30 con fallos |
| **Total directo** | **≈ $0,10–0,45/mes** |
| Peor caso de abuso (concurrencia 2 saturada todo el mes) | ≈ $20–25/mes (requests + cómputo + ingesta de logs); visible en la alarma y el budget; corte con `control_app_paused = true` |

Indirecto: el polling y los comandos SSM no cuentan como actividad del watcher (solo el adaptador del runtime), así que la app no alarga el uptime. Solo hold (≤ 12 h, acotado por max uptime) y pin (indefinido, ≈ $1,97/día) lo alargan; la UI muestra ese costo.

Con `enable_control_app = false` (default de esta PR) el costo es $0: no se crea ningún recurso; solo cambia la política inline del host (Deny, sin costo) y, al publicar, el bundle.

Apagado y kill switch:

- Nada queda encendido; la Lambda cuesta $0 sin uso.
- Pausa inmediata in-place: `control_app_paused = true` → concurrencia reservada 0 → `429`.
- Revocación sin apply: `REPLACE_ME` en el token y rotar `session_key`.
- Retirar el módulo (`enable_control_app = false` después de activarlo) choca con `prevent_destroy` y requiere intervención humana; no forma parte de ningún rollback automático.
- Cuota: reservar 2 de concurrencia exige margen sobre el mínimo no reservado de la cuenta; `agent-host-start` ya reserva 1. Verificar antes del apply (humano).

## Orden de commits (una rama, una PR)

Mensajes en inglés, sin trailers `Co-Authored-By` si el remoto es `in-ventures` (aquí el remoto es `gsulloa`; seguir la atribución que indique el orquestador). Cada commit con `make check` verde.

1. `feat(host): add agent-host-remote for status, hold and graceful stop` — `host/core/bin/agent-host-remote`, `tests/fixtures/bin/systemd-run`, `tests/core/remote.bats`.
2. `feat(control): add control Lambda API with cookie sessions` — `lambda/control/{app,auth,ops}.py` (con `static/` mínimo: `index.html` placeholder válido para que el loader funcione), `lambda/control/README.md`, `tests/static/control_handler_test.py`, `tests/static/control-app.bats` (casos 1–2, 9 y los de API).
3. `feat(control): add installable PWA shell, service worker and icons` — `lambda/control/static/*`, `scripts/gen-control-icons.py`, PNGs, casos estáticos 10–15 del bats y tests de estáticos del Python.
4. `feat(infra): add control_app module wired behind enable_control_app` — `modules/control_app/*`, `modules/host/iam.tf`, `envs/prod/{main,variables,outputs}.tf`, `envs/prod/terraform.tfvars`, casos 3–8 del bats.
5. `docs: document the phone control app` — `docs/control-app.md`, `docs/remote-start.md`, `docs/operations.md`, `README.md`, `tests/README.md`, `modules/control_app/README.md`.

## Criterios de aceptación

### Verificables localmente (G2/G3, sobre el HEAD de la PR)

- [ ] `make check-strict` verde.
- [ ] `modules/control_app` crea Lambda `${name}-control` (python3.12, arm64, 256 MB, 15 s, concurrencia `paused ? 0 : 2`, env cifrado con la CMK, `prevent_destroy`) y Function URL `NONE`, `BUFFERED`, sin `cors`, con `prevent_destroy` y los dos `aws_lambda_permission`.
- [ ] La política IAM coincide con la sección IAM; no hay `AWS-RunShellScript`, `TerminateInstances` ni `DeleteTags`; `CreateTags` restringido a `IdleShutdown` ∈ {`enabled`,`disabled`}.
- [ ] Los 3 documentos SSM son privados, con comando fijo y `target_type` de instancia; `RemoteHold` usa `allowedPattern`.
- [ ] `/agent-host/control/token` y `/agent-host/control/session_key`: `SecureString`, CMK, `REPLACE_ME`, `ignore_changes`, `prevent_destroy`.
- [ ] El rol del host deniega `ssm:GetParameter*` sobre `/agent-host/control*`.
- [ ] Alarma `auth_failed` sin `alarm_actions`; metric filter sin `default_value`; log group 14 días con `alias/aws/logs`.
- [ ] `enable_control_app` default `false` y explícito en tfvars; `envs/prod` valida.
- [ ] Todo `/api/*` sin sesión válida → `401` sin llamadas EC2/SendCommand; placeholder/corto/vacío → autenticación siempre falla.
- [ ] Métodos mutantes sin Origin/JSON/`X-Agent-Host` → `403`.
- [ ] Ningún log contiene token, `session_key`, cookie ni body (probado).
- [ ] `agent-host-remote`: hold validado (≤ 43200), status allowlist < 2 KB, stop en orden y no bloqueado por pre-stop (probado).
- [ ] PWA: manifest instalable, SW network-only para `/api/*`, CSP sin inline, íconos 192/512/maskable/apple-touch 180 reproducibles.
- [ ] Sin cambios en SG/ingress; sin NAT, EIP, ALB, CloudFront.
- [ ] `bin/agent-host`, `lambda/start.py` y `modules/remote_start/*` sin cambios; `tests/static/remote-start.bats` pasa.
- [ ] `git diff main --stat` no incluye `.terraform/`, zips, state, tfplan ni `__pycache__`.

### Manuales (humano, tras un despliegue autorizado; evidencia sin URL, token ni cookies)

- [ ] `terraform plan` con `enable_control_app = true`: solo creaciones de la app, update in-place de `aws_iam_role_policy.host` y de `/agent-host/config/bundle_key`, y el **replace esperado** de `aws_s3_object.host_bundle` (requiere aprobación humana explícita por CLAUDE.md). Ningún otro replace/destroy.
- [ ] Secretos fijados fuera del repo; `make provision` publica `agent-host-remote`.
- [ ] iOS: "Agregar a inicio" abre standalone con ícono; vincula y persiste al reabrir. Android: "Instalar app", standalone, maskable correcto.
- [ ] Desde `stopped`, Encender llega a "Lista" con uptime y costo; confirma o descarta `kms:CreateGrant` (si sobra, retirarlo en una PR posterior).
- [ ] Hold 1h: `hold-until` coincide y `reason = hold`; quitar hold lo elimina.
- [ ] Pin on/off cambia el tag y `state.json.pinned` en el siguiente tick.
- [ ] Apagar ordenado ejecuta pre-stop y llega a `stopped`; forzado funciona con SSM detenido.
- [ ] Token o cookie inválidos → `401`; 10 fallos en 5 min ponen la alarma en ALARM (sin notificación SNS, por decisión 5).
- [ ] `control_app_paused = true` → `429`, sin replace.
- [ ] Rotar `session_key` desloguea en ≤ 5 min.
- [ ] Desde el host, `aws ssm get-parameter --name /agent-host/control/token` falla con AccessDenied.
- [ ] El watcher sigue apagando por idle con la app haciendo polling.

## Rollout y rollback (fuera del pipeline; humano o colaborador autorizado)

Rollout: verificar cuota de concurrencia → `enable_control_app = true` → revisar `terraform plan` completo (ver aceptación manual) → apply autorizado → fijar secretos → `make provision` → instalar en el teléfono → aceptación manual.

Rollback: `control_app_paused = true` (in-place) y/o `REPLACE_ME` en el token; revertir código de la Lambda (update in-place, la URL no cambia); retirar recursos solo con intervención humana. El host no depende de la app: CLI y watcher siguen igual.

## Seguimientos (issues aparte, no en esta PR)

1. `REPLACE_ME` aceptado por `lambda/start.py`.
2. `kms:CreateGrant` en `agent-host-start` si la aceptación confirma que hace falta.
3. Topic SNS con CMK y permiso para `cloudwatch.amazonaws.com`; luego enlazar la alarma `auth_failed`.
4. Exposición del token de remote-start al rol del host (mismo Deny).
5. Pin con expiración (lógica en el watcher) si el costo de pin olvidado preocupa.
6. Redacción "Creates/deletes" de Pin en `docs/operations.md`.
