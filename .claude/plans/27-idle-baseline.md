# Issue #27: la inactividad cuenta desde la sesión anterior y el fin del setup no reinicia la cuenta

## Handoff y estado

- Issue: https://github.com/gsulloa/agent-host-infra/issues/27 (leída completa con `gh issue view 27`).
- Plan: `.claude/plans/27-idle-baseline.md` (este archivo, sin commitear).
- Rama: `fix/27-idle-baseline`. Base: `main` (`5748602`). PR: pendiente.
- Rol: planner. Modelo: Claude `opus` (Claude Code, según MODELS.md). Etapa G1, ronda 0.
- Coder previsto: Claude `sonnet`. Reviewer: Claude `opus` (otro tier).
- Resultados previos: la issue trae el análisis de causa raíz (H1 ~90 %, H2 ~8 %, H3 ~2 %) y las decisiones
  del usuario ("lo recomendado"):
  - Fix H1: la inactividad se cuenta desde `max(last_activity, boot_time)`, y el fin del setup cuenta como
    actividad.
  - Las sesiones SSM interactivas **no** cuentan como actividad. Hay que documentarlo.
  - H2: solo un endurecimiento trivial de `publish_metrics`, y solo si es seguro.
- Trabajo en paralelo: el pipeline de la #26 modifica `host/core/bin/agent-host-setup*` y
  `host/core/lib/pipeline.sh`. **Este plan no toca esos archivos** (tampoco `host/core/lib/setup.sh`). El
  fin del setup se deriva del lease que ya existe.
- Ninguna etapa opera AWS ni ejecuta Terraform. El despliegue (bundle del host y código de la Lambda de
  control) queda **fuera** del pipeline y requiere una solicitud expresa del usuario (ver "Despliegue").

## Verificación contra el código (base `5748602`)

| Tema | Hallazgo | Referencia |
|---|---|---|
| `boot_time` | `AGENT_HOST_BOOT_TIME` → `date -d "$(uptime -s)"` → `stat -c %Y /proc/1` → `now`. `uptime -s` se calcula como `now - /proc/uptime`, así que puede variar ±1 s entre ticks. El marker T-5 usa `boot_time` en la clave (`notified-idle-${boot_time}-…`). El último fallback (`now`) deja al host en `boot_grace` para siempre (uptime 0): es fail-open y ya existía antes de este cambio. | `host/core/bin/agent-host-idle-check:73-83`; `host/core/bin/agent-host-remote:39-50` (duplicado) |
| `state.json` / `last_activity` | Está en `/var/lib/agent-host` (volumen raíz) y sobrevive al stop/start. Se lee sin validar contra el boot: `last_activity` pisa a `boot_time`. `failures` y `last_restart` también vienen del boot anterior. No se guarda `boot_id`. | `agent-host-idle-check:85-96`, `:228-249` |
| Refresco de actividad | Solo `runtime_active == 1` refresca `last_activity` y borra los markers T-5. Hoy ese bloque va **antes** del cálculo de pin, hold y lease. | `:137-141` vs `:143-167` |
| Lease de setup | `/run/agent-host/setup-holds/session.*` (tmpfs). Se crea con `start`/`until` (máx. 3600 s) y el trap `cleanup` lo **borra** al salir, así que tras el fin no queda rastro. `setup_lease_active` valida dueño, symlinks y rango. | `host/core/lib/setup.sh:227-255`; `host/core/bin/agent-host-setup:41-56,93` |
| Hold | Epoch en `/var/lib/agent-host/hold-until`; `provision` (`clear_stale_hold`) lo borra si cambió `boot_id` (archivo `boot-id` en el mismo directorio). | `agent-host-idle-check:149-158`; `host/core/provision:254-270` |
| Orden de decisión | pinned → max_uptime → boot_grace → hold → setup → active → idle≥límite ⇒ shutdown. | `:172-190` |
| Aviso T-5 | Sale una vez por episodio si `decision=keep`, no hay pin/hold/runtime/setup y `idle ∈ [25, 30) min`. Si idle salta de "protegido" a 8 h, el aviso no sale nunca. | `:192-198`; `notify_once` en `host/core/lib/common.sh:176-194` |
| Status remoto | `agent-host-remote status` filtra `state.json` a una lista blanca de claves (`idle_seconds, decision, reason, hold_until, pinned, uptime_seconds, updated_at, runtime`). Una clave nueva (`boot_id`) **no** sale. | `agent-host-remote:67-109`; `tests/core/remote.bats:48` |
| App de control | `_host_body`: `idle = state.idle_seconds + (host_now - updated_at)`; `remaining = max(0, limit-idle, boot+grace-now, hold_until-now)`. Con un `state.json` del boot anterior (antes del primer tick, `OnBootSec=2min`), `updated_at` es anterior a `boot_time` y el idle mostrado es enorme. El hold se trata como "remaining = hold_until - now", lo que deja de ser cierto si el hold pasa a refrescar la actividad. | `lambda/control/app.py:316-357`; `tests/static/control_handler_test.py:432-478` |
| CLI `make status` | Imprime `state.json` tal cual (no calcula nada). | `bin/agent-host:242-268` |
| Métricas | `publish_metrics` sale con 0 **en silencio** si faltan `aws`, `jq` o IMDS, o si falla el `jq` del payload; solo avisa si falla `put-metric-data`. Tiene un único caller (idle-check). La unit no fija `PATH`, pero el PATH por defecto de systemd incluye `/usr/local/bin`, así que no hace falta tocar la unit. | `common.sh:160-174`; `host/core/systemd/agent-host-idle.service` |
| Tests | En `tests/core/idle-check.bats` todos los casos usan `AGENT_HOST_BOOT_TIME=1699990000` y no hay ninguno con estado de un boot anterior. | — |

## Alcance

1. **Base de inactividad por boot** (`agent-host-idle-check`):
   - `last_activity = max(last_activity, boot_time)` cuando `boot_time` es confiable;
   - si `last_activity` no es numérico o está en el futuro (por un salto de reloj), se acota a `now`;
   - se guarda `boot_id` en `state.json`. Si el `boot_id` guardado existe y es distinto del actual, se
     descartan `last_activity`, `failures` y `last_restart` del boot anterior y se borran los markers
     `notified-idle-*` viejos.
2. **Señales del operador como actividad.** El lease de setup vigente, el hold vigente y el pin refrescan
   `last_activity = now` en cada tick (igual que `runtime_active`) y borran los markers T-5. Al terminar
   cualquiera de ellos queda la ventana completa de `idle_minutes` con aviso T-5. El fin del setup se deriva
   del lease: el último tick que vio el lease vigente fija `last_activity`. **No** se edita el setup.
   - Decisión explícita (la recomendada en la issue): el **hold** también refresca. Lo extiendo al **pin**
     por coherencia, ya que al quitar el pin no se apaga sin aviso en el tick siguiente; esto se documenta.
     Ninguno de los dos cambia la precedencia: `max_uptime` sigue ganando a hold y setup, y el pin sigue
     ganando a todo.
3. **`boot_time` estable.** Un helper compartido `agent_host_boot_time` en `common.sh` prioriza
   `/proc/stat` `btime` (valor fijo del kernel), luego `uptime -s` y luego `stat /proc/1`, y lo usan
   `agent-host-idle-check` y `agent-host-remote`. Si todos fallan, idle-check usa `now` como hoy (sin
   empeorar el fail-open) y **no** aplica el acotado a `boot_time` en ese tick.
4. **App de control** (`lambda/control/app.py`, solo `_host_body`):
   - si `state.updated_at` falta o es anterior a `boot_time`, el estado es del boot anterior: se ignoran su
     `idle_seconds`, `reason`, `decision`, `pinned` y `updated_at`, y se usa
     `idle_seconds = max(0, host_now - boot_time)`;
   - el candidato del hold pasa de `hold_until - now` a `hold_until - now + limit_seconds`, que es el
     tiempo real hasta el apagado con la nueva semántica.
   - No cambian los estáticos ni `APP_VERSION`.
5. **H2, endurecimiento trivial:** `publish_metrics` registra `log warn` (con un motivo concreto) cuando
   faltan `aws` o `jq`, cuando no hay instance-id de IMDS o cuando falla el payload, en vez del `return 0`
   silencioso. Sigue devolviendo 0, porque nunca debe abortar el tick. No se tocan alarmas, Lambda ni IAM.
6. **Docs:** `docs/operations.md`, `docs/control-app.md` y `host/runtimes/paseo/README.md`, incluida la
   política sobre sesiones SSM.
7. **Tests:** bats y python (ver "Pruebas").

## Exclusiones

- No contar sesiones SSM/SSH ni port-forwards como actividad (decisión del usuario). No se cambia
  `shell_sessions_active` ni el test `interactive shell sessions do not keep the host alive`.
- No tocar `host/core/bin/agent-host-setup*`, `host/core/lib/setup.sh` ni `host/core/lib/pipeline.sh` (#26).
- No tocar alarmas CloudWatch, `lambda/stop.py`, la Lambda heartbeat, Terraform, IAM, SG ni SSM.
- No cambiar `boot_grace`, `max_uptime`, los límites, el timer ni la unit systemd.
- No exponer `boot_id` ni `last_activity` en `agent-host-remote status` (la lista blanca no cambia).
- No corregir el fail-open de `boot_time = now` más allá del punto 3 (queda anotado como riesgo).
- No cambiar `clear_stale_hold` ni el formato de `hold-until`.
- No exponer el lease de setup en el status remoto. Con el refresco, `idle_seconds` ya queda en ≤60 s
  mientras el setup corre, así que la UI muestra unos 30 min restantes, que es una cota inferior correcta.

## Archivos

| Archivo | Cambio |
|---|---|
| `host/core/lib/common.sh` | Nuevos `agent_host_boot_time` y `agent_host_boot_id`; warns en `publish_metrics`. |
| `host/core/bin/agent-host-idle-check` | Usa los helpers; valida y acota el estado; detecta el cambio de boot; reordena pin/hold/lease antes del refresco; el refresco incluye setup, hold y pin; `boot_id` en el estado; comentario de cabecera actualizado. |
| `host/core/bin/agent-host-remote` | `boot_time()` delega en `agent_host_boot_time` (con fallback a `now`). |
| `lambda/control/app.py` | `_host_body`: estado viejo y candidato del hold. |
| `tests/core/idle-check.bats` | Tests nuevos y ajuste de 1 test existente (ver abajo). |
| `tests/static/control_handler_test.py` | Ajuste de `test_host_remaining_uses_hold_and_boot_grace` y test nuevo de estado viejo. |
| `docs/operations.md` | Sección "Idle shutdown", "Hold", "Pin" y política de sesiones. |
| `docs/control-app.md` | Texto de hold/estimación de apagado y del estado viejo. |
| `host/runtimes/paseo/README.md` | Nota sobre qué cuenta como actividad. |

`tests/core/remote.bats` no debería necesitar cambios (fija `AGENT_HOST_BOOT_TIME`). Si alguno falla, el
coder lo investiga antes de editarlo.

## Pasos

### 1. `host/core/lib/common.sh`

Después de `agent_host_now`:

```bash
# Boot epoch. /proc/stat btime is a fixed kernel value; `uptime -s` is derived
# from now - /proc/uptime and may jitter by a second between calls.
agent_host_boot_time() {
	local value
	if [[ -n "$AGENT_HOST_BOOT_TIME" ]]; then
		printf '%s\n' "$AGENT_HOST_BOOT_TIME"
		return 0
	fi
	value=$(awk '$1 == "btime" { print $2; exit }' /proc/stat 2>/dev/null || true)
	if [[ ! "$value" =~ ^[1-9][0-9]*$ ]]; then
		value=$(date -d "$(uptime -s 2>/dev/null)" +%s 2>/dev/null || true)
	fi
	if [[ ! "$value" =~ ^[1-9][0-9]*$ ]]; then
		value=$(stat -c %Y /proc/1 2>/dev/null || true)
	fi
	[[ "$value" =~ ^[1-9][0-9]*$ ]] || return 1
	printf '%s\n' "$value"
}

# Kernel boot id; changes on every boot. Tests override AGENT_HOST_BOOT_ID.
agent_host_boot_id() {
	local value=${AGENT_HOST_BOOT_ID:-}
	if [[ -z "$value" && -r /proc/sys/kernel/random/boot_id ]]; then
		value=$(head -c 64 /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '[:space:]' || true)
	fi
	[[ "$value" =~ ^[A-Za-z0-9-]{1,64}$ ]] || return 1
	printf '%s\n' "$value"
}
```

- Añadir `AGENT_HOST_BOOT_ID=${AGENT_HOST_BOOT_ID:-}` junto a los otros defaults del encabezado.
- `publish_metrics`: reemplazar los `return 0` silenciosos por un warn y `return 0`, con mensajes
  distintos y sin datos sensibles:
  - `'metrics skipped: aws CLI not found'`;
  - `'metrics skipped: jq not found'`;
  - `'metrics skipped: no instance id from IMDS'`;
  - `'metrics skipped: invalid metric payload'`.
  Se mantiene el `return 0` temprano y silencioso cuando `AGENT_HOST_METRICS != on`. No hay que cambiar
  nada más: idle-check corre con `set -e`, y el warn va a stderr (journal) devolviendo 0.

### 2. `host/core/bin/agent-host-idle-check`

Cambios en orden (el resultado debe pasar `shellcheck` y `shfmt` vía `make fmt`/`make check`):

1. **Cabecera:** actualizar el comentario de señales:
   - runtime activo, lease de setup, hold y pin refrescan la actividad;
   - las shells interactivas y las sesiones SSM solo se informan, no cuentan;
   - la inactividad nunca empieza antes del boot actual.
2. **Boot time** (reemplaza `:73-83`):
   ```bash
   now=$(agent_host_now)
   boot_time_known=1
   if ! boot_time=$(agent_host_boot_time); then
   	boot_time=$now
   	boot_time_known=0
   fi
   boot_id=$(agent_host_boot_id || true)
   ```
   Eliminar la línea `AGENT_HOST_BOOT_TIME=${AGENT_HOST_BOOT_TIME:-}` duplicada de idle-check (la define
   `common.sh`). Si se conserva, que no rompa nada.
3. **Lectura y saneo del estado** (reemplaza `:85-96`):
   - leer además `state_boot_id=$(jq -r '.boot_id // empty' …)`;
   - validar `last_activity`, `failures` y `last_restart` con `^[0-9]+$`; si no son válidos, usar
     `boot_time`, `0` y `0`;
   - **cambio de boot:** si `-n "$boot_id"`, `-n "$state_boot_id"` y son distintos:
     `last_activity=$boot_time; failures=0; last_restart=0;` y
     `rm -f "${AGENT_HOST_STATE_DIR}/notified-idle-"* 2>/dev/null || true`. Un estado sin `boot_id` (legado o
     de antes de este cambio) **no** dispara el reset: lo cubre el acotado siguiente. Esto evita romper el
     test de los 3 fallos en Linux, donde `/proc/sys/kernel/random/boot_id` existe;
   - **acotado:** `if [[ "$boot_time_known" == 1 ]] && ((last_activity < boot_time)); then last_activity=$boot_time; fi`
     y `if ((last_activity > now)); then last_activity=$now; fi`.
   - Comentario: `# state.json survives stop/start on the root volume; idle never predates this boot.`
4. **Reordenar:** mover los bloques de pin (`:143-147`), hold (`:149-158`) y lease de setup (`:160-167`)
   para que queden **antes** del bloque de refresco de actividad (`:135-141`). La lógica de cada bloque no
   cambia.
5. **Refresco** (reemplaza `:135-141`):
   ```bash
   # Only a running agent counts as workload activity (plan decision 6). Operator
   # keep-alive signals (setup lease, hold, pin) also refresh the baseline so that
   # when they end the host gets the full idle window and the T-5 warning.
   # Interactive shells and SSM sessions are reported but never reset idle.
   if [[ "$runtime_active" == 1 || "$setup_hold_active" == 1 ||
   	"$hold_active" == 1 || "$pinned" == 1 ]]; then
   	last_activity=$now
   	rm -f "${AGENT_HOST_STATE_DIR}/notified-idle-${boot_time}-"* 2>/dev/null || true
   fi
   ```
6. **Sin cambios** en `uptime_seconds`, `idle_seconds = now - last_activity`, el orden de decisión, la
   condición T-5, los reinicios ni el apagado.
7. **Estado:** añadir `boot_id` a ambas ramas de escritura:
   - con jq: `--arg boot_id "$boot_id"` y `boot_id:$boot_id` en el objeto (string vacío si no se conoce);
   - sin jq: `"boot_id":"%s"` en el `printf`.
   No se agregan otras claves.

### 3. `host/core/bin/agent-host-remote`

`boot_time()` pasa a:
```bash
boot_time() {
	local now=$1
	agent_host_boot_time || printf '%s' "$now"
}
```
Mantener la salida sin salto de línea extra si el `printf '{…"boot_time":%s…}'` lo requiere. Como
`agent_host_boot_time` imprime `\n` y `$(...)` lo recorta, `boot=$(boot_time "$now")` queda igual. Se
conserva la validación `[[ "$boot" =~ ^[0-9]+$ ]] || boot=$now`.

### 4. `lambda/control/app.py` (`_host_body`)

```python
boot_time = parsed["boot_time"]
if state is not None:
    updated_at = state["updated_at"]
    stale = updated_at is None or updated_at < boot_time
    if stale:
        # state.json from a previous boot (before the first watcher tick):
        # idle never predates this boot, mirror the watcher baseline.
        idle_seconds = max(0, host_now - boot_time)
        updated_at = None
        reason = decision = None
    else:
        ... (lógica actual: idle_seconds, pinned |= state.pinned, reason/decision del estado)
```
- Si `state is None`, se mantiene el comportamiento actual (`idle_seconds = None`, `remaining = None`).
- El candidato del hold: `hold_until - host_now + limit_seconds if hold_until > host_now else 0`.
- `reason`/`decision` del body salen de las variables locales (None si el estado es viejo).
- `pinned` solo se combina con `state["pinned"]` si el estado no es viejo.
- No cambian `ops.py`, los estáticos ni `APP_VERSION` (`app.js` ya muestra `-` cuando `reason` es null:
  `static/app.js:127`).

### 5. Docs

- `docs/operations.md`, sección "Idle shutdown":
  - la inactividad se cuenta desde la última actividad **de este arranque**, y nunca antes del boot. Un
    encendido sin uso se apaga a los `idle_minutes` (30) del arranque, con aviso T-5 a los 25;
  - cuentan como actividad un agente corriendo (adaptador `active:true`), el lease de `make setup`, un hold
    vigente y el pin. Al terminar cualquiera de ellos hay `idle_minutes` completos más el aviso T-5;
  - **no** cuentan las sesiones SSM (`make connect`, `make ssh`, el terminal de `make setup` después de que
    el asistente termina) ni SSH ni el polling de la app. Para trabajo interactivo largo hay que usar
    `make hold ARGS=2h`;
  - `state.json` guarda `boot_id`, y el estado de un boot anterior se descarta;
  - en "Hold": al expirar o al quitarlo quedan `idle_minutes` más con aviso;
  - en "Pin": al quitarlo quedan `idle_minutes` más (salvo max uptime ya superado);
  - si el watcher no puede publicar métricas, deja un warn `metrics skipped: …` en
    `make logs ARGS=idle`, y la alarma heartbeat podría detener el host.
- `docs/control-app.md`: la estimación de apagado con hold es `hold + idle_minutes`. Antes del primer tick
  tras el arranque, la app ignora el estado del boot anterior y muestra la inactividad desde el arranque.
  La línea "Polling does not keep the host up" se mantiene.
- `host/runtimes/paseo/README.md` (Limitations o una nota cerca de `paseo schedule`): solo los agentes
  `running` y las requests de cliente de los últimos 120 s cuentan como actividad Paseo. Un port-forward SSM
  abierto sin tráfico no cuenta. Para el resto de las señales, ver `docs/operations.md`.

### 6. Verificación local

`make fmt` (si está disponible), luego `make check` y `make check-strict`. El coder informa las
herramientas omitidas.

## Pruebas

### `tests/core/idle-check.bats` (nuevos)

Constantes: `BOOT=1699990000` (el `setup()` ya lo exporta), `inactive='{"runtime":"fake","status":"ok","active":false,"signals":{},"reasons":[]}'`.

1. **state of a previous boot does not count toward idle (boot_grace)**: `state.json` =
   `{last_activity: BOOT-28800, failures:0, last_restart:0}`, `NOW=BOOT+480`, inactivo ⇒
   `reason=boot_grace`, `idle_seconds=480`, `last_activity=BOOT`. Es el escenario exacto de la issue.
2. **previous-boot state: keep at 16 min, T-5 at 26, shutdown at 30**: mismo estado inicial.
   - `NOW=BOOT+960` ⇒ `decision=keep`, `reason=keep`, `idle_seconds=960`, sin wall.
   - `NOW=BOOT+1560` ⇒ `keep` y `wc -l wall.log = 1`.
   - `NOW=BOOT+1800` ⇒ `shutdown`, `reason=idle`.
3. **boot id change discards previous counters**: `AGENT_HOST_BOOT_ID=boot-new`, estado
   `{boot_id:"boot-old", last_activity: BOOT+900, failures:2, last_restart:0}`. El reloj del boot anterior
   iba adelantado, así que el acotado no basta. Crear el marker `notified-idle-1-1500`. `NOW=BOOT+1000`, sin
   `FAKE_ACTIVITY_JSON` (adaptador unknown), `AGENT_HOST_DRY_RUN=0` ⇒ `failures=1`, ninguna línea
   `restart` en `systemctl.log`, `last_activity=BOOT`, `boot_id="boot-new"` en el estado y el marker borrado.
4. **legacy state without boot_id keeps counters**: `AGENT_HOST_BOOT_ID=boot-new`, estado
   `{failures:2,last_restart:0,last_activity:BOOT}` sin `boot_id`, `DRY_RUN=0`, `NOW=BOOT+100` ⇒ reinicia
   una vez (equivale al test existente con `boot_id` presente en el entorno).
5. **setup end counts as activity**: estado `{last_activity:BOOT}`, lease `start=BOOT+2900`,
   `until=BOOT+6500`, `NOW=BOOT+3000`, inactivo ⇒ `reason=setup`, `last_activity=BOOT+3000`. Borrar el
   lease (`rm -rf …/session.test`), y luego:
   - `NOW=BOOT+3060` ⇒ `keep`/`keep`, `idle_seconds=60`;
   - `NOW=BOOT+4500` ⇒ `keep` y 1 línea de wall;
   - `NOW=BOOT+4800` ⇒ `shutdown`/`idle`.
   Crear el lease con `chmod 755` como en los tests existentes.
6. **hold expiry leaves a full idle window**: estado `{last_activity:BOOT}`, `NOW=BOOT+3000`,
   `hold-until=BOOT+3600` ⇒ `reason=hold`, `last_activity=BOOT+3000`. Después:
   - `NOW=BOOT+3590` ⇒ `hold`, `last_activity=BOOT+3590`;
   - `NOW=BOOT+3650` (hold vencido) ⇒ `keep`, `idle_seconds=60`;
   - `NOW=BOOT+3590+1800` ⇒ `shutdown`/`idle`.
7. **unpin leaves a full idle window**: estado de un boot anterior, tag `IdleShutdown=disabled`,
   `NOW=BOOT+3000` ⇒ `pinned`, `last_activity=BOOT+3000`. Con el tag `enabled` y `NOW=BOOT+3060` ⇒ `keep`,
   `idle_seconds=60`.
8. **max uptime still wins over previous-boot state, hold and setup**: estado de un boot anterior,
   `NOW=BOOT+13*3600`, hold vigente y lease vigente ⇒ `shutdown`/`max_uptime`.
9. **future or invalid last_activity is clamped**: con `last_activity: NOW+999` ⇒ `idle_seconds=0`; con
   `last_activity: "x"` y `NOW=BOOT+960` ⇒ `idle_seconds=960`.
10. **publish_metrics warns instead of failing silently**: en un `bash` hijo con
    `PATH="$TMPDIR_TEST/nometrics"` (un directorio vacío, sin `aws`), hacer `source common.sh`, luego
    `AGENT_HOST_METRICS=on publish_metrics '[]'` ⇒ `status 0` y salida con `metrics skipped: aws CLI not found`.
    Hay que invocar bash por ruta absoluta (`/bin/bash` o `"$BASH"`) y usar `run --separate-stderr` o
    `2>&1`.

### `tests/core/idle-check.bats` (ajuste obligatorio)

- `a future hold keeps the host and an expired hold does not`: con el refresco, el segundo run en el mismo
  `NOW` da `idle=0` ⇒ `keep`. Cambiar el segundo run a `hold-until=NOW-1` **y** `NOW=NOW+1800` ⇒
  `shutdown`/`idle`. La intención del test ("un hold vencido no protege") no cambia.
- Los demás tests existentes deben pasar sin cambios. Lo comprobé a mano:
  - `setup lease keeps idle host…`: en `1699996500` idle=3500 ⇒ `idle`;
  - `corrupt…`: los leases inválidos no refrescan ⇒ `idle`;
  - `pin max uptime…`: no hay aserciones sobre idle;
  - `T-5…` y `interactive…`: sin estado previo ⇒ base `BOOT`.

### `tests/static/control_handler_test.py`

- `test_host_remaining_uses_hold_and_boot_grace`: con `hold_until=1700003000` y `now=1700000000`, la
  expectativa pasa de `3000` a `4800` (`3000 + 1800`).
- Nuevo `test_host_ignores_state_from_previous_boot`:
  - `set_host_output(boot_time=1699999520, state={…HOST_OUT.state, "updated_at":1699000000, "idle_seconds":28761, "reason":"idle", "decision":"shutdown", "pinned": True})`;
  - esperar `idle.seconds == 480`, `idle.remaining_seconds == 1320`, `idle.reason is None`,
    `idle.updated_at is None`, `max_uptime_remaining_seconds == 43200-480` (el `pinned` viejo se ignora) y
    `shutdown_estimate_seconds == 1320`.
- `test_host_probe` (estado vigente) no cambia: 610 / 1190 / 38200.

### Comandos

```sh
bats tests/core/idle-check.bats tests/core/remote.bats
PYTHONDONTWRITEBYTECODE=1 python3 tests/static/control_handler_test.py
make check
make check-strict
```

## Criterios de aceptación

- [ ] Con un `state.json` de un boot anterior, el host no se apaga antes de `idle_minutes` desde el
  arranque, y el aviso T-5 sale a los `idle_minutes - warn_min` (tests 1 y 2).
- [ ] Al terminar `make setup` (el lease desaparece), el host no se apaga antes de `idle_minutes` desde el
  último tick con lease, y avisa en T-5 (test 5). No se edita ningún archivo de setup.
- [ ] Al vencer el hold o quitar el pin quedan `idle_minutes` con aviso (tests 6 y 7). `max_uptime` y el pin
  conservan su precedencia (test 8 y tests existentes).
- [ ] Un cambio de `boot_id` descarta `last_activity`, `failures` y `last_restart` del boot anterior; un
  estado sin `boot_id` sigue funcionando (tests 3 y 4).
- [ ] `idle_seconds` en `state.json`, la métrica `IdleSeconds` y la app de control reflejan la base nueva.
  La app ignora el estado de un boot anterior y estima el hold como `hold + idle_minutes`.
- [ ] `publish_metrics` deja un warn en vez de fallar en silencio, sin cambiar su código de salida (test 10).
- [ ] Las sesiones SSM siguen sin contar como actividad, y está documentado (operations y README Paseo).
- [ ] `make check-strict` en verde sobre el HEAD de la rama. No se tocan archivos de la #26.

## IAM / SG / secretos (blast radius)

- **IAM:** sin cambios. `publish_metrics` usa el mismo `cloudwatch:PutMetricData`; los warns no llaman a
  APIs nuevas.
- **SG:** sin cambios. Se mantiene sin ingress.
- **Secretos:**
  - no se leen ni se escriben secretos;
  - `boot_id` no es un secreto y además no sale por el status remoto (lista blanca);
  - los mensajes de warn no incluyen ARNs, tokens ni la respuesta de IMDS;
  - el refresco por pin y hold usa archivos y tags que ya existen y que solo root y el operador
    autenticado pueden cambiar;
  - el lease conserva su validación de dueño, symlinks y tope de 1 h.
- **Riesgo de fail-open:** que el host quede encendido de más. Las cotas:
  - hold ≤ 12 h (`MAX_HOLD_SECONDS`) + 30 min;
  - lease ≤ 1 h + 30 min;
  - pin: ya era indefinido por diseño;
  - `max_uptime` (12 h) y la red heartbeat no cambian.
  Queda el fail-open previo si no se puede determinar `boot_time` (fallback `now`), pero con `/proc/stat`
  como primera fuente es prácticamente inalcanzable en Linux. No se amplía.

## Costos y apagado

- Instancia `m7g.large`, unos 0,0816 USD/h:
  - encendido sin uso: se apaga a los 30 min del arranque, en vez de unos 15 min (el comportamiento con el
    bug). Son unos +0,02 USD por encendido, y el apagado a 15 min nunca fue el comportamiento documentado;
  - fin de setup, hold o pin: +30 min como máximo, unos 0,04 USD por episodio.
- Sin recursos nuevos, sin NAT, sin EIP y sin nada siempre encendido.
- El apagado sigue garantizado por:
  - idle a 30 min con aviso T-5;
  - `max_uptime` a 12 h (no cambia, gana sobre hold y setup);
  - la red heartbeat (`agent-host-heartbeat` → `lambda/stop.py`), que no cambia.

## Despliegue (fuera del pipeline, solo con solicitud expresa del usuario)

- Cambia el contenido de `host/`, así que cambia el hash del bundle. Eso implica:
  - un `aws_s3_object.host_bundle` nuevo (clave nueva, `create_before_destroy`, y el objeto viejo se elimina);
  - una actualización in-place de `aws_ssm_parameter.bundle_key`.
- Cambia `lambda/control/app.py`, así que hay una actualización in-place del código de
  `agent-host-control`.
- Hay que revisar el plan completo. El reemplazo del objeto del bundle requiere la confirmación humana que
  exige CLAUDE.md. En el host: `make provision`, o el siguiente arranque.
- Mitigación hasta desplegar: `make hold ARGS=1h` justo después de `make up` y otra vez al terminar
  `make setup`.

PLAN: READY
