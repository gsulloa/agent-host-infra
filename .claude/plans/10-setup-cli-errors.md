# Issue #10: errores engañosos de `make setup` y `make provision`

## Handoff y estado

- Issue: https://github.com/gsulloa/agent-host-infra/issues/10 — "make setup y make provision fallan con errores engañosos (formato de error del AWS CLI v2 e instancia apagada)". Leída completa con `gh issue view 10 --repo gsulloa/agent-host-infra`.
- Plan: `.claude/plans/10-setup-cli-errors.md` (este archivo, sin commitear).
- Rama: `fix/10-setup-cli-errors`. Base: `main` (`5b38a24`). PR: pendiente.
- Rol: planner. Modelo: Claude `opus` (Claude Code, según MODELS.md). Etapa G1, ronda 0. Resultados previos: ninguno; la issue trae el análisis de causa raíz.
- Coder previsto: Claude `sonnet`. Reviewer: Claude `opus`.
- Sin operaciones AWS ni Terraform mutante en ninguna etapa de este plan. Nada de esto autoriza un despliegue.

## Verificación de la issue contra el código (main 5b38a24)

Los números de línea de la issue coinciden con `bin/agent-host` en main: `ssm_run` 96-120, `send-command` 101-106, `wait_ssm_online` 122-133, `cmd_start` 146-163, `cmd_stop` 165-175, `cmd_status` 177-204, `cmd_ssh` 206-216, `cmd_tunnel` 218-226, `cmd_connect` 228-240, `setup_document_safe` 244-255, `setup_preferences_safe` 257-277, `cmd_setup` 279-334 (preflight 289-307, regex en 303, `die` en 305, `cmd_start` en 308), `cmd_hold` 353-363, `cmd_logs` 383-402, `cmd_provision` 404-408. El fixture `tests/fixtures/setup/aws:17-24` solo emite el formato antiguo. El README exige AWS CLI v2 (`README.md:30`), así que es válido exigir el código de salida 254 de v2 para errores de servicio.

Correcciones y añadidos respecto de la issue (el coder debe seguir este plan, no la propuesta literal de la issue, en estos puntos):

1. **Helper con varias líneas.** El `aws_error_code` propuesto recorre todas las líneas y acepta la primera que coincida. Un stderr cuya primera línea es otra cosa (p. ej. un error de red) y que trae en una línea posterior `An error occurred (InvalidDocument) when calling the GetDocument operation:` se aceptaría como ausencia. Corrección: evaluar **solo la primera línea no vacía**; si no coincide, `unknown`. Se saltan líneas vacías porque el CLI v2 antepone una línea vacía (se ve en la salida de `provision` de la issue).
2. **Fixture de `send-command`.** La issue propone que `send-command` falle con `InvalidInstanceId` cuando `SETUP_INSTANCE_STATE != running`. Eso rompe el test existente `stopped setup starts waits and propagates...` (`tests/cli/setup.bats:36-42`): el fake sigue diciendo `stopped` después de `start-instances` y el health/capability fallaría. Corrección: el fake registra un marcador `"$AWS_CALLS.started"` en `start-instances`; el estado efectivo es `running` si existe el marcador y `SETUP_INSTANCE_STATE` (por defecto `running`) en caso contrario. La carrera se simula con una variable aparte (`SETUP_SEND_MODE=invalid-instance`).
3. **`tests/cli/config.bats` se rompe y la issue no lo menciona.** Su fake (líneas 8-24) responde `stopped` a todo en el modo por defecto y `assert_call` (39-43) inspecciona la llamada `.[0]`. Al añadir la comprobación previa a `tunnel`/`ssh`, esos tests fallarían. Hay que actualizar el fake y `assert_call` (detalle en el paso 6).
4. **`cmd_start` llama a `cmd_connect --info` (línea 161).** Si `cmd_connect` incorpora `require_host_online`, `up` y `setup` harían dos llamadas extra innecesarias justo después de esperar SSM. Corrección: extraer `show_connect_info` sin comprobación y usarla desde `cmd_start`.
5. **Modo `network` del fixture.** Hoy sale con 254 (`tests/fixtures/setup/aws:24`). Un error de conexión real en CLI v2 sale con 255. Corregir a 255 para que el caso sea realista.
6. **No imprimir valores de AWS sin validar.** El `require_host_online` propuesto imprime `${state}` y `${ping}` tal cual. Deben validarse con una gramática cerrada antes de mostrarse (paso 3).
7. **`tests/README.md`** también describe la cobertura de `tests/cli`; hay que actualizarlo.
8. **Fuera de alcance confirmado:** el `get-command-invocation ... StandardOutputContent` final de `ssm_run` (117-118) y `instance_state` en `cmd_start`/`cmd_status` siguen dejando pasar su stderr; no se tocan aquí, salvo en el nuevo `require_host_online`, que sí clasifica.

## Alcance

Incluye:

- Helper `aws_error_code` en `bin/agent-host` que extrae únicamente el código de error tipado de AWS de un stderr capturado, aceptando el formato antiguo y el prefijo opcional exacto `aws: [ERROR]: `.
- Preflight de `cmd_setup`: ausencia de `SSM-SessionManagerRunShell` aceptada solo con `rc == 254` y código `InvalidDocument`; todo lo demás falla cerrado mostrando solo la clase de error. Mismo tratamiento de clase para el fallo de lectura de `AWS-StartInteractiveCommand`.
- `require_host_online` (estado EC2 `running` + SSM `Online`) en `provision`, `hold`, `logs` (ambas ramas), `connect` (ambas ramas), `ssh` y `tunnel`, con mensaje que contiene `run 'make up' first`. Sin arranque automático.
- Traducción de errores de `send-command` en `ssm_run`, con mensaje accionable para `InvalidInstanceId`.
- Fixtures y bats con ambos formatos, suplantación e instancia apagada.
- `docs/operations.md`, `tests/README.md`.

Exclusiones (no tocar):

- Crear/modificar/gestionar con Terraform `SSM-SessionManagerRunShell` o las preferencias de logging de la cuenta.
- Arranque automático o un flag `--start` en `provision`/`logs`/`hold`/etc.
- Flags de bypass del preflight. No relajar `setup_document_safe` ni `setup_preferences_safe`.
- IAM, security groups, vigilante de inactividad, Lambda de arranque remoto, Terraform, cloud-init, `host/**`.
- `cmd_start` con instancia en `stopping` (`IncorrectInstanceState`), `cmd_status`, `cmd_stop`, `cmd_pin`, `cmd_refresh`: sin cambios de comportamiento.
- Desplegar el bundle o ejecutar cualquier `terraform apply`.
- No tocar los cambios ajenos del worktree `sassy-squid`.

## Archivos

| Archivo | Cambio |
| --- | --- |
| `bin/agent-host` | Helpers `aws_error_code` y `aws_error_class`, `require_host_online`, `show_connect_info`; preflight de `cmd_setup` (289-307); `ssm_run` (101-106); llamadas en `cmd_ssh` (206-216), `cmd_tunnel` (218-226), `cmd_connect` (228-240), `cmd_hold` (353-363), `cmd_logs` (383-402), `cmd_provision` (404-408); `cmd_start` (161). |
| `tests/fixtures/setup/aws` | Formato de error parametrizable, modos nuevos, estado efectivo con marcador de arranque, `SETUP_SSM_PING`, `SETUP_SEND_MODE`, `SETUP_EC2_MODE`, `start-session` genérico. |
| `tests/cli/setup.bats` | Ampliar `unset` (línea 14); casos en ambos formatos; suplantación; clase de error sin texto crudo. |
| `tests/cli/ssm-commands.bats` (nuevo) | Comandos SSM con instancia apagada/arrancando/sin SSM, camino feliz de `provision`, carrera `InvalidInstanceId`, regresión de `stop`. |
| `tests/cli/config.bats` | Fake por defecto `running`/`Online`, `CLI_INSTANCE_STATE`, `assert_call` sobre la llamada `start-session`. |
| `docs/operations.md` | Secciones "Logs and provisioning" (72-83), "Recovery" (141-149), "First-use acceptance" paso 2 (174-180), "Connection" (205-210), "Interactive personal setup" (234-265). |
| `tests/README.md` | Cobertura de `tests/cli/setup.bats` y del nuevo `tests/cli/ssm-commands.bats`. |

## Pasos de implementación

### 1. Helper de clasificación (`bin/agent-host`, después de `aws_cli`, línea ~85)

```bash
# Print only the typed AWS error code (for example InvalidDocument) found on the
# first nonempty stderr line for the expected operation. Accepts the legacy
# format and the exact "aws: [ERROR]: " prefix; anything else prints "unknown".
# Never prints the AWS message itself.
aws_error_code() {
	local file=$1 operation=$2 line pattern
	[[ "$operation" =~ ^[A-Za-z]{1,64}$ ]] || die 'internal error: invalid AWS operation name'
	pattern='^(aws: \[ERROR\]: )?An error occurred \(([A-Za-z][A-Za-z0-9._]{0,63})\) when calling the '"$operation"' operation:'
	while IFS= read -r line || [[ -n "$line" ]]; do
		[[ -n "$line" ]] || continue
		if [[ "$line" =~ $pattern ]]; then
			printf '%s\n' "${BASH_REMATCH[2]}"
		else
			printf 'unknown\n'
		fi
		return 0
	done <"$file"
	printf 'unknown\n'
}
```

Reglas:

- Patrón en una variable (portabilidad y shellcheck); anclado con `^`; prefijo opcional **exacto** `aws: [ERROR]: ` (un espacio, mayúsculas, dos puntos). Variantes como `aws: [WARN]: `, `xaws: [ERROR]: ` o `[ERROR]: ` dan `unknown`.
- Solo la primera línea no vacía. Nunca un `grep` sin anclar ni búsqueda en todas las líneas.
- `operation` es un literal interno (`GetDocument`, `SendCommand`, `DescribeInstances`), nunca del usuario.
- El código devuelto tiene gramática cerrada (`[A-Za-z][A-Za-z0-9._]{0,63}`) y se puede imprimir. El mensaje de AWS nunca se imprime.
- Se elimina el uso de `grep` en el preflight (línea 303).

Opcional para no repetir lógica, un formateador de la clase:

```bash
# Args: code, cli exit status. Prints "<code>" or "unknown error, CLI exit <rc>".
aws_error_class() {
	if [[ "$1" == unknown ]]; then printf 'unknown error, CLI exit %s\n' "$2"; else printf '%s\n' "$1"; fi
}
```

`rc` viene de `$?` y es numérico; imprimirlo es seguro.

### 2. Preflight de `cmd_setup` (`bin/agent-host:289-307`)

Sustituir el bloque por:

- Archivo de error: `SETUP_ERROR_FILE=$(mktemp)` (variable **global**, no `local`, para que la vea el trap), `chmod 0600`, y `trap 'rm -f "${SETUP_ERROR_FILE:-}"' EXIT` (borrado al salir por `die`, `exit` o señal fatal; best-effort). Al terminar el preflight: `rm -f "$SETUP_ERROR_FILE"`, `SETUP_ERROR_FILE=''`. No interfiere con el trap `HUP INT TERM` posterior (línea 318), que no toca `EXIT`.
- Lectura de `AWS-StartInteractiveCommand`, distinguiendo dos fallos:
  - El CLI falla (`rc != 0`): `code=$(aws_error_code "$SETUP_ERROR_FILE" GetDocument)` → `die "cannot read the AWS interactive session document ($(aws_error_class "$code" "$rc")); setup stopped before personal input"`.
  - Leído pero `setup_document_safe` lo rechaza: conservar el mensaje actual `cannot verify the AWS interactive session document; setup stopped before personal input`.
- Lectura de `SSM-SessionManagerRunShell`:
  - Capturar `rc` sin que `set -e` aborte: `rc=0; document=$(aws_cli ssm get-document ... 2>"$SETUP_ERROR_FILE") || rc=$?`.
  - `rc == 0`: si `setup_preferences_safe` falla → mensaje actual (línea 301) sin cambios.
  - `rc != 0`: `code=$(aws_error_code "$SETUP_ERROR_FILE" GetDocument)`.
    - `rc == 254` **y** `code == InvalidDocument` → preferencias ausentes; continuar.
    - `AccessDeniedException` → `die "cannot read Session Manager preferences (AccessDeniedException): ssm:GetDocument on SSM-SessionManagerRunShell is required; review the operator policy deliberately; setup stopped"`.
    - `ExpiredTokenException` | `UnrecognizedClientException` | `InvalidClientTokenId` → `die "cannot read Session Manager preferences (<code>): refresh AWS credentials for the selected profile; setup stopped"`.
    - `InvalidDocument` con `rc != 254` y cualquier otro código → `die "cannot read Session Manager preferences (<code>); setup stopped"` (para `InvalidDocument` con rc inesperado mostrar `InvalidDocument, CLI exit <rc>`).
    - `unknown` → `die "cannot read Session Manager preferences (unknown error, CLI exit <rc>); setup stopped"`.
- Nunca imprimir `$document` ni el archivo de error. El orden se mantiene: todo el preflight antes de `cmd_start` (línea 308), así que ningún fallo arranca la instancia.

### 3. `require_host_online` (`bin/agent-host`, después de `instance_state`, línea ~94)

```bash
# Fail fast, without starting the instance, unless EC2 is running and SSM Online.
require_host_online() {
	local state ping rc=0 err
	err=$(mktemp)
	chmod 0600 "$err"
	state=$(instance_state 2>"$err") || rc=$?
	if ((rc != 0)); then
		local code
		code=$(aws_error_code "$err" DescribeInstances)
		rm -f "$err"
		die "could not read instance state ($(aws_error_class "$code" "$rc"))"
	fi
	rm -f "$err"
	[[ "$state" =~ ^[a-z-]{1,32}$ ]] || state=unknown
	case "$state" in
	running) ;;
	stopped | stopping) die "instance ${INSTANCE_ID} is ${state}; run 'make up' first (starting it incurs compute cost)" ;;
	pending) die "instance ${INSTANCE_ID} is starting; run 'make up' first to wait for SSM and health" ;;
	*) die "instance ${INSTANCE_ID} is ${state}; cannot run commands over SSM; run 'make up' first" ;;
	esac
	ping=$(aws_cli ssm describe-instance-information \
		--filters "Key=InstanceIds,Values=${INSTANCE_ID}" \
		--query 'InstanceInformationList[0].PingStatus' --output text 2>/dev/null || true)
	[[ "$ping" =~ ^[A-Za-z]{1,32}$ ]] || ping=unknown
	[[ "$ping" == Online ]] ||
		die "SSM agent on ${INSTANCE_ID} is not Online (${ping}); run 'make up' first to wait for it"
}
```

Notas: `ssm describe-instance-information` para una instancia no registrada devuelve `None` (pasa la gramática y se muestra como `None`, es aceptable). Si `instance_state` devuelve `None`/`terminated`/`shutting-down`, cae en `*`. `INSTANCE_ID` ya viene de config validada por `require_instance`; no se interpola en nada más que el mensaje.

Llamadas (siempre **después** de validar argumentos locales, para no tocar AWS con un uso inválido, y **antes** de cualquier `send-command`/`start-session`):

- `cmd_provision` (404-408): tras `require_instance`.
- `cmd_hold` (353-363): tras `seconds=$(parse_duration "$1")` y antes de `ssm_run`.
- `cmd_logs` (383-402): tras el `case` del `target` (validación) y antes de la rama `--follow`/`ssm_run`, de modo que cubre ambas ramas.
- `cmd_connect` (228-240): al principio tras `require_instance`, cubre `--info` e interactivo. Para `--info`, delegar en `show_connect_info`.
- `cmd_ssh` (206-216): antes de imprimir el snippet o de `start-session` (el snippet puede quedar antes; preferible tras la comprobación para no confundir).
- `cmd_tunnel` (218-226): tras validar `port`.

`show_connect_info` (nuevo, sin comprobación), que conserva exactamente el comportamiento actual:

```bash
show_connect_info() {
	ssm_run 60 'sudo -u agent /opt/agent-host/runtime/connect.sh --info' ||
		die 'could not read connection info'
}
```

- `cmd_connect --info`: `require_host_online` y luego `show_connect_info`.
- `cmd_start` línea 161: `cmd_connect --info || true` pasa a `show_connect_info || true`. Hoy el `|| true` no evita la salida porque `die` llama a `exit`; se mantiene igual a propósito (sin cambio de comportamiento de `up`). Mejorar eso queda fuera de alcance.

No añadir la comprobación a `cmd_start`, `cmd_setup`, `cmd_status`, `cmd_stop`, `cmd_pin`, `cmd_refresh`.

### 4. `ssm_run` (`bin/agent-host:96-106`)

```bash
	local command_id err rc=0 code
	err=$(mktemp)
	chmod 0600 "$err"
	command_id=$(aws_cli ssm send-command ... --query 'Command.CommandId' --output text 2>"$err") || rc=$?
	if ((rc != 0)); then
		code=$(aws_error_code "$err" SendCommand)
		rm -f "$err"
		if [[ "$code" == InvalidInstanceId ]]; then
			log "error: send-command failed (InvalidInstanceId): instance is not running or not registered in SSM; run 'make up' first"
		else
			log "error: send-command failed ($(aws_error_class "$code" "$rc"))"
		fi
		return 1
	fi
	rm -f "$err"
```

- `ssm_run` puede ejecutarse en subshell (`capability=$(ssm_run ...)` en `cmd_setup`, `output=$(ssm_run ...)` en `cmd_status`), donde no rige un trap `EXIT` del padre; por eso aquí el borrado es explícito en ambos caminos.
- `return 1`, no `die`: los llamadores deciden (`wait_health` y `cmd_stop` descartan stderr; `cmd_status` también). El texto crudo de AWS deja de mostrarse en `provision`, `hold`, `logs` y `connect --info`.
- El resto de `ssm_run` (polling y lectura final) no cambia.

### 5. Fixture `tests/fixtures/setup/aws`

Mantener la regla del docstring: registra argv, nunca ejecuta comandos remotos. Cambios:

- Variable `SETUP_AWS_ERROR_FORMAT` (`legacy` por defecto, `v2`). Función `aws_fail(code, operation, rc=254, message=RAW)`: escribe en stderr `"\naws: [ERROR]: "` (v2) o `""` (legacy) + `f"An error occurred ({code}) when calling the {operation} operation: {message}\n"` y `sys.exit(rc)`. Usar el canario `RAW_AWS_TEXT_726` en todos los mensajes para poder afirmar que no se imprime.
- `get-document` de `SSM-SessionManagerRunShell`, modos (`SETUP_AWS_MODE`):
  - `default`: `InvalidDocument`, 254.
  - `denied`: `AccessDeniedException`, 254.
  - `expired`: `ExpiredTokenException`, 254.
  - `network`: stderr `"\nCould not connect to the endpoint URL: RAW_AWS_TEXT_726\n"`, **255**.
  - `spoof`: `AccessDeniedException`, 254, con mensaje `RAW_AWS_TEXT_726 An error occurred (InvalidDocument) when calling the GetDocument operation: absent`.
  - `spoof-multiline`: primera línea `Could not connect to the endpoint URL: RAW_AWS_TEXT_726`, segunda línea con el formato elegido y `InvalidDocument`; 255. (Prueba la regla de primera línea no vacía.)
  - `spoof-254-multiline`: igual que el anterior pero con `exit 254` (aísla la regla de primera línea de la regla del rc).
  - `bad-prefix`: `aws: [WARN]: An error occurred (InvalidDocument) when calling the GetDocument operation: RAW_AWS_TEXT_726`, 254.
  - `invalid-rc`: `InvalidDocument` con el formato elegido y `exit 255`.
  - `wrong-operation`: `InvalidDocument` pero `when calling the DescribeDocument operation`, 254.
  - Los modos existentes (`s3`, `cw`, `profile`, `unknown`, `invalid`, `document`, `missing`, `old`, `health`, `result-*`) no cambian.
- `get-document` de `AWS-StartInteractiveCommand`: nuevo modo `doc-denied` → `aws_fail('AccessDeniedException', 'GetDocument')`.
- Estado EC2 efectivo: `start-instances` escribe `"$AWS_CALLS.started"`. `describe-instances` imprime `running` si existe el marcador, si no `SETUP_INSTANCE_STATE` (por defecto `running`). Modo `SETUP_EC2_MODE=denied` → `aws_fail('UnauthorizedOperation', 'DescribeInstances')`. `ec2 wait ...` sale 0 sin salida (ya ocurre).
- `describe-instance-information`: imprimir `SETUP_SSM_PING` (por defecto `Online`).
- `send-command`: si el estado efectivo no es `running` o `SETUP_SEND_MODE == 'invalid-instance'` → `aws_fail('InvalidInstanceId', 'SendCommand', message='Instances not in a valid state for account RAW_AWS_TEXT_726')`. Además clasificar `kind = 'provision'` cuando el comando contenga `agent-host-provision`, `kind = 'hold'` para `hold-until`, `kind = 'logs'` para `journalctl`, `kind = 'info'` para `connect.sh --info` (los demás quedan `health`); `get-command-invocation` de `StandardOutputContent` imprime `ok` para esos kinds nuevos y `Status` `Success`.
- `start-session`: si no hay `--parameters`, o el `command` no termina en `--request <32 hex>`, registrar y `sys.exit(0)` (sesiones genéricas de `ssh`/`tunnel`/`connect`/`logs --follow`). Solo el comando de setup sigue el flujo actual.

### 6. `tests/cli/config.bats`

- Fake (líneas 8-24) en el modo por defecto: `describe-instance-information` → `Online`; `describe-instances` → `os.environ.get('CLI_INSTANCE_STATE', 'running')`; resto → `stopped` como hoy (no se usa). Mantener el modo `health-fail`.
- `unset CLI_AWS_MODE CLI_INSTANCE_STATE` en `setup()` (línea 31).
- `file timeouts configure start rather than preinitialized defaults` (114-120): `export CLI_INSTANCE_STATE=stopped` para conservar las 3 llamadas esperadas.
- `assert_call` (39-43): validar que **todas** las llamadas usan la región (`all(.[]; .[0:2] == ["--region", $region])`), que hay exactamente una llamada `start-session` y que esa llamada contiene la instancia y el `localPortNumber` esperado. Ya no depender de `.[0]`.

### 7. `tests/cli/setup.bats`

- Línea 14: añadir al `unset` `SETUP_AWS_ERROR_FORMAT SETUP_SSM_PING SETUP_SEND_MODE SETUP_EC2_MODE`.
- Nuevo: `missing preferences continue in legacy and v2 error formats`: para `fmt in legacy v2`, modo `default`, estado 0, exactamente una `start-session`, sin `start-instances` (instancia `running`). Limpiar `AWS_CALLS` y `*.request/.kind/.result/.started` entre iteraciones.
- Ampliar `recorded unknown denied and malformed preferences fail closed before startup` (44-53) o crear uno nuevo con el bucle `fmt in legacy v2` × `mode in denied expired network spoof spoof-multiline spoof-254-multiline bad-prefix invalid-rc wrong-operation doc-denied`: estado 1; `AWS_CALLS` no vacío; sin `describe-instances|start-instances|start-session|send-command`; la salida **no** contiene `RAW_AWS_TEXT_726` ni `An error occurred`.
- Mensajes de clase (ambos formatos):
  - `denied` y `spoof` → salida contiene `(AccessDeniedException)` y `review the operator policy`.
  - `expired` → `(ExpiredTokenException)` y `refresh AWS credentials`.
  - `network`, `spoof-multiline`, `bad-prefix` → `unknown error, CLI exit` (con 255/254 según modo).
  - `spoof-254-multiline` → `unknown error, CLI exit 254`.
  - `invalid-rc` → `InvalidDocument, CLI exit 255`.
  - `doc-denied` → `cannot read the AWS interactive session document (AccessDeniedException)`.
- Los tests existentes deben seguir verdes sin relajar ninguna aserción.

### 8. `tests/cli/ssm-commands.bats` (nuevo)

`setup()` igual al de `tests/cli/setup.bats` (fixture `tests/fixtures/setup/aws`, `INSTANCE_ID=i-fake`, `AGENT_HOST_CONFIG` temporal, `unset` de todas las `SETUP_*`). No requiere PTY.

Casos:

1. Para `state in stopped stopping pending` × comandos `provision`, `hold 1h`, `logs`, `logs runtime --follow`, `connect`, `connect --info`, `ssh`, `tunnel`: estado 1; salida contiene `run 'make up' first`; en `AWS_CALLS` hay `describe-instances` y **no** hay `send-command`, `start-session` ni `start-instances`.
2. `SETUP_INSTANCE_STATE=running` con `SETUP_SSM_PING` en `ConnectionLost` y `None`: estado 1, `not Online`, `run 'make up' first`, sin `send-command`/`start-session`/`start-instances`.
3. Valor de estado no conforme (p. ej. `SETUP_INSTANCE_STATE='bad state;$(x)'`): el mensaje muestra `unknown`, no el valor.
4. `SETUP_EC2_MODE=denied` en ambos formatos: estado 1, `could not read instance state (UnauthorizedOperation)`, sin `RAW_AWS_TEXT_726`.
5. Camino feliz `provision` (`running`/`Online`): estado 0; exactamente un `send-command`, que contiene `agent-host-provision`; sin `start-instances`.
6. Camino feliz `ssh`, `tunnel`, `connect`, `logs runtime --follow`: estado 0, exactamente una `start-session`.
7. Carrera: `running`/`Online` + `SETUP_SEND_MODE=invalid-instance` en ambos formatos, para `provision`, `hold 1h`, `logs`, `connect --info`: estado 1; salida contiene `send-command failed (InvalidInstanceId)` y `run 'make up' first`; no contiene `RAW_AWS_TEXT_726` ni `Instances not in a valid state`.
8. Argumentos inválidos no tocan AWS: `hold` sin duración, `hold abc`, `logs bogus` con instancia `stopped`: estado 1, mensaje de uso/validación, `AWS_CALLS` inexistente.
9. Regresión `stop` con `SETUP_INSTANCE_STATE=stopped`: estado 0 (pre-stop falla en silencio por `InvalidInstanceId`, luego `stop-instances` y `wait`), salida contiene `pre-stop failed; continuing` y `stopped i-fake`, no contiene `RAW_AWS_TEXT_726`.
10. Regresión `up` con instancia `stopped`: llama a `start-instances` y termina con estado 0; un único `describe-instances` previo a `start-instances` (no hay comprobación duplicada por `show_connect_info`).
11. Regresión `status` con `stopped`: estado 0, imprime `state:    stopped`, sin `send-command`.

### 9. Documentación

`docs/operations.md`:

- "Logs and provisioning" (72-83): `provision`, `logs`, `hold`, `connect`, `ssh` y `tunnel` requieren la instancia `running` y SSM `Online`; no la arrancan (por costo). Si no lo está, el CLI se detiene con `run 'make up' first`. Si el vigilante la apaga a mitad, `send-command` se reporta como `InvalidInstanceId` con la misma pista. Recomendar `make hold ARGS=1h` antes de provisiones largas.
- "Hold" (52-59) y "Connection" (205-210): una línea remitiendo al requisito anterior.
- "Recovery" (143-149): fila "Health fails" → `make up` (si está apagada), luego `make logs ARGS=runtime` y `make provision`; nueva fila `run 'make up' first` / `InvalidInstanceId` → `make up` y reintentar.
- "First-use acceptance" paso 2 (174-180): sustituir "a human must start it and wait for SSM" por el orden explícito: apply autorizado (bundle con `setup-v2`), `make up` (o arranque manual y espera de SSM `Online` si la salud falla por secretos pendientes), `make provision`, `make setup`.
- "Interactive personal setup" (249-265): la ausencia de `SSM-SessionManagerRunShell` (`InvalidDocument`) se reconoce con el formato antiguo y con el prefijo `aws: [ERROR]: ` del CLI v2 (solo código de salida 254 y en la primera línea del error). Cuando setup se detiene muestra solo la clase (código AWS o `unknown error, CLI exit N`), nunca el texto de AWS. `AccessDeniedException` → revisión deliberada de la política; `ExpiredTokenException`/`UnrecognizedClientException`/`InvalidClientTokenId` → renovar credenciales del perfil; `unknown` → red/configuración local del CLI. Sin bypass.

`tests/README.md`: describir `tests/cli/setup.bats` (formatos de error, suplantación, clase de error) y `tests/cli/ssm-commands.bats` (instancia apagada, SSM no Online, carrera, regresiones de `stop`/`up`/`status`).

## Criterios de aceptación

- [ ] `make setup` continúa cuando `SSM-SessionManagerRunShell` no existe, con error en formato antiguo y con prefijo `aws: [ERROR]: ` (fixtures `default` × `legacy|v2`).
- [ ] La ausencia se acepta solo si: `rc == 254`, la **primera línea no vacía** del stderr coincide con el patrón anclado (prefijo opcional exacto) para la operación `GetDocument`, y el código es `InvalidDocument`.
- [ ] AccessDenied, credenciales expiradas, red, códigos desconocidos, prefijos alterados, suplantación en el mensaje o en una línea posterior, rc inesperado, operación distinta, documentos con grabación y JSON inválido detienen setup antes de `describe-instances`, `start-instances`, `send-command` y `start-session`.
- [ ] Los mensajes de error de setup y de `ssm_run`/`require_host_online` incluyen solo la clase (código AWS o `unknown error, CLI exit N`); nunca el mensaje crudo de AWS ni contenido de documentos (canario `RAW_AWS_TEXT_726` ausente).
- [ ] `provision`, `hold`, `logs` (ambas ramas), `connect` (ambas ramas), `ssh` y `tunnel` fallan rápido con `run 'make up' first` si la instancia no está `running` o SSM no está `Online`, sin `start-instances`, `send-command` ni `start-session`.
- [ ] `ssm_run` traduce `InvalidInstanceId` a `send-command failed (InvalidInstanceId): ... run 'make up' first`.
- [ ] `up`, `setup`, `status` y `down` mantienen su comportamiento; los tests existentes siguen verdes sin relajar aserciones.
- [ ] Ningún cambio en `setup_document_safe`, `setup_preferences_safe`, Terraform, IAM, SG, `host/**` ni `lambda/**`.
- [ ] `docs/operations.md` y `tests/README.md` actualizados.
- [ ] `make check` y `make check-strict` en verde sobre HEAD.

## Comprobaciones

```sh
cd /Users/gabrielulloa/.paseo/worktrees/198rmpdt/agent-host-10
bats tests/cli                 # iteración rápida
make fmt                       # shfmt/terraform fmt
make check                     # gate local del coder (G2)
make check-strict              # gate estricto del reviewer/orquestador (G3/G4)
git diff --stat main...HEAD    # solo los archivos listados arriba
```

Herramientas presentes en esta máquina al planificar: bash 5.2, bats, shellcheck, shfmt, jq, rg, python3, terraform, tflint, trivy, checkov, gitleaks. `make check-strict` es ejecutable localmente. Ninguna comprobación toca AWS: los fakes interceptan `aws` vía `PATH`.

## Riesgos y blast radius

- **IAM:** sin cambios de políticas. `require_host_online` usa `ec2:DescribeInstances` y `ssm:DescribeInstanceInformation`, que el operador ya necesita para `up`/`status`. Si falta `ssm:DescribeInstanceInformation`, los comandos afectados mostrarán `not Online (unknown)` en vez de seguir; es el mismo requisito de `make up` (documentado en "Recovery").
- **Security groups:** sin cambios; no hay ingress. SSM sigue siendo el único transporte.
- **Secretos y fugas:** el cambio reduce la exposición: deja de imprimir el stderr crudo de `send-command`, y setup sigue sin imprimir documentos ni errores. Lo único que se imprime es un código con gramática cerrada, un rc numérico y estados EC2/SSM validados por regex. Los archivos temporales de error se crean con `mktemp` + `chmod 0600` y se borran en todos los caminos (trap `EXIT` en `cmd_setup`; borrado explícito en `ssm_run` y `require_host_online`, que pueden correr en subshell). Contienen solo mensajes de error de AWS, nunca credenciales ni entrada personal.
- **Seguridad del preflight:** se mantiene fail-closed. La relajación es mínima y explícita (prefijo exacto opcional). El ancla en la primera línea no vacía y el `rc == 254` impiden suplantaciones por contenido del mensaje o por líneas posteriores. Sin bypass.
- **Comportamiento:** comandos que antes intentaban `send-command`/`start-session` contra una instancia apagada ahora fallan antes, con dos llamadas de lectura adicionales cuando está encendida (latencia de ~1 s). Riesgo de carrera con el vigilante cubierto por la traducción en `ssm_run`.

## Costo y apagado

- Costo nuevo: ninguno. No se crean recursos. Las llamadas `DescribeInstances`/`DescribeInstanceInformation` no tienen costo.
- Se refuerza el control de costo: ningún comando arranca la instancia de forma implícita; solo `up` y `setup` lo hacen, como hasta ahora. El vigilante de inactividad y su apagado no cambian.

PLAN: READY — `/Users/gabrielulloa/.paseo/worktrees/198rmpdt/agent-host-10/.claude/plans/10-setup-cli-errors.md`
