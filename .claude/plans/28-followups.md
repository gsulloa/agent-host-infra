# Issue #28: seguimientos de #21/#24/#25 (secretos con `--value`, señal en runuser, menores) y de #29/#30

## Handoff y estado

- Issue: https://github.com/gsulloa/agent-host-infra/issues/28 — "Seguimientos: secretos con --value en
  otras guías, reenvío de señal en runuser y menores de la PR #25". En alcance: el cuerpo **y** el
  comentario https://github.com/gsulloa/agent-host-infra/issues/28#issuecomment-7947306153 (seguimientos de
  #29 y #30). Leída con `gh issue view 28 --comments`.
- Plan: `.claude/plans/28-followups.md`.
- Rama: `fix/28-followups` (worktree `agent-host-28`), creada desde `origin/main` en `a0e6912`.
- Base: `main`. PR: pendiente.
- Rol: planner. Etapa G1, ronda 0. Modelo: Claude `opus`. Coder previsto: Claude `sonnet`; reviewer:
  Claude `opus` (MODELS.md, harness Claude Code).
- Resultados previos: ninguno en esta issue. Planes relacionados leídos: 23 (helper de secretos de
  control-app), 22 (pipeline y `runuser`), 27 (idle baseline, `boot_id`), 26 (pin de git, `debpin.sh`).
- Este plan no autoriza desplegar, ejecutar Terraform ni operar AWS. Ningún archivo nuevo debe contener
  rutas locales absolutas, nombres de perfil AWS reales ni emails; usar `AWS_PROFILE=<perfil>` si hace falta.

## Resumen de decisiones

| Punto | Decisión |
| --- | --- |
| 1. `--value` en guías | Helper documentado `put_agent_secret` en `docs/operations.md` (mismo método que `put_control_secret`), todas las guías lo referencian; test repo-wide que prohíbe `--value` y `file:///dev/stdin`; el helper se **ejecuta** en bash y zsh con un `aws` falso compartido. |
| 2. Señal en `runuser` | **Implementar** (no solo documentar). `mode_user` ejecuta `pipeline_install` como job en su propio grupo de procesos (`set -m`, precedente en `setup_foreground`) y reenvía INT/TERM/HUP a ese grupo. ~15 líneas, sin depender de detalles de `runuser`, con test de señales por PID/archivo sin tiempos frágiles. |
| 3. Menores de #25 | `rm -P` eliminado (no-op en macOS actual) y texto corregido; comentarios de bloques `sh` movidos a prosa (no a líneas propias: en zsh sin `interactivecomments` una línea `# ...` también falla); `>|`; test de restos por ruta real; argv del fake ya no hueco; aviso de account ID en P2; `node` (y `python3`, `codex`) en Requisitos con test. |
| #29 octal | Regex `^(0|[1-9][0-9]{0,11})$` para `last_activity`, `failures`, `last_restart`, `hold_until` en `agent-host-idle-check`; mismo arreglo en `agent-host-remote status` (`hold_until` y `limit()`), que hoy emite JSON inválido con `0999`. |
| #29 hold heredado | El watcher descarta (y borra) un `hold-until` cuyo **mtime** es anterior al boot actual. Se usa mtime y no el cambio de `boot_id` de `state.json`, porque un `make hold` hecho en los 2 min previos al primer tick tras el arranque sería borrado por error. `agent-host-remote status` lo ignora (sin borrar). |
| #29 comentario `btime` | Corregido en `common.sh`. |
| #30 regex de origen | Anclar al inicio del campo URL de `apt-cache madison` (la issue dice "policy", el código usa `madison`). |
| #30 segunda regex de `debpin` | **No es redundante** (valida que, tras quitar epoch y revisión, el upstream no esté vacío y empiece por dígito: `1:abc-1`, `1:-1`). Se conserva, se comenta y se cubre con tests directos de `debpin_upstream` sensibles a su eliminación. |

## Diagnóstico (con evidencia)

### 1. Secretos con `--value`

`git grep -n -- '--value'` (fuera de `.claude/plans/`) encuentra secretos en argv/historial en:

| Archivo | Líneas | Secreto |
| --- | --- | --- |
| `README.md` | 59-60 | `/agent-host/common/gh_token --value '<pat>'` |
| `docs/operations.md` | 128-129 | igual |
| `envs/prod/README.md` | 29-30 | igual |
| `docs/remote-start.md` | 17-19 | `/agent-host/remote-start/token --value "$(openssl rand -hex 32)"` |
| `modules/remote_start/README.md` | 28-29 | igual, además **sin** `--key-id alias/agent-host` (drift #17) |

Los únicos otros `--value` son `systemctl show ... -p MainPID --value` en `host/core/bin/agent-host-setup:76,77,116`
(no son secretos). `tests/static/control-app.bats:212-231` solo prohíbe `--value` en `docs/control-app.md`.

Secretos que gestiona Terraform (`modules/host/ssm.tf:22`, `:61-89`): `/agent-host/common/{gh_token,
claude_code_oauth_token,anthropic_api_key,openai_api_key}`, `/agent-host/runtime/<runtime>/<secret>` (Paseo:
`daemon_password`, `host/runtimes/paseo/manifest.env:5`) y `/agent-host/remote-start/token`. Los de control
(`/agent-host/control/*`) ya tienen `put_control_secret`.

Restricciones verificadas localmente (macOS, bash 5.2 y zsh):
- `IFS= read -rs v` lee de un pipe en bash y zsh (rc 0 con salto de línea final; rc 1 sin él).
- Un intervalo ERE `{8,4096}` **falla** en zsh/macOS (`maximum repetition exceeds 255`) y bash devuelve 2.
  El largo se valida con `${#value}`, no con intervalos > 255.
- Con `set -o noclobber`, `printf ... >"$tmp"` falla en ambos shells porque `mktemp` ya creó el archivo;
  `>|"$tmp"` funciona.

### 2. Señal del timeout externo

`host/core/bin/agent-host-pipeline:54-57`: `timeout -k 10s 600 runuser -u agent -- env -i ... bash ... --user`.
`runuser -u` (como `su -c`) crea una sesión nueva; al recibir SIGTERM lo reenvía solo a su hijo directo (el
bash `--user`) y luego lo mata. El grupo de `timeout` no incluye esa sesión. En `mode_user` (`:68-87`) el
bash de primer nivel llama `pipeline_install` (función subshell `( ... )`, `host/core/lib/pipeline.sh:212-232`)
en primer plano y **sin trap**: muere por SIGTERM y deja huérfano al subshell que tiene el lock
(`flock`) y a su paso en curso (acotado por `_pipeline_run`, hasta 240 s + 5 s). El comentario de
`pipeline.sh:19-28` y `docs/operations.md:384-393` documentan esa limitación.

Experimento local (bash 5.2 + GNU `timeout`), réplica mínima del diseño elegido: con `set -m` + `pipeline_install &`
+ trap que hace `kill -TERM -- "-$job"`, un SIGTERM al bash de primer nivel termina con rc 130 y el proceso
hoja (`sleep`) muere; sin el cambio, rc 143 y la hoja sigue viva. Sin mensajes de job control en stderr.

Alternativas descartadas:
- `setsid` + `kill -- -PGID` desde el bash `--user`: depende de que `runuser` haga `setsid` (detalle interno);
  en tests, sin `runuser`, matar el propio grupo mataría a bats. Además GNU `timeout` crea su propio grupo,
  así que un kill de grupo no alcanza a los pasos de `_pipeline_run`; igual hace falta la cadena de traps.
- `timeout --foreground`: solo señaliza al hijo directo (`runuser`); no resuelve nada.
- Kill desde root (`pkill -s <sid>`): más código privilegiado y búsqueda de PIDs con carreras.
- Solo documentar: aceptable por la issue, pero el arreglo es pequeño, local a `mode_user`, con precedente en
  el repo (`setup_foreground` usa `set -m`) y verificable con un test robusto. Es la opción más segura.

### 3. Menores de #25

- `tests/static/control-app.bats:301-331`: comprueba `ls -A "$tmpdir"` con `TMPDIR=$tmpdir`, pero `mktemp` en
  macOS no usa ese `TMPDIR` (la issue lo reporta), así que no mide nada.
- `:262-296`: el `aws` falso hace `shift 2` en el bucle hasta vaciar `$@` y luego pasa `"$@"` (vacío) a Python;
  `assert not any(value in arg for arg in sys.argv[1:])` solo ve la ruta y el log: hueco.
- `docs/control-app.md:111,134,140,150-152`: afirma que `rm -P` sobrescribe en macOS; en macOS actual `-P` no
  tiene efecto (se conserva por compatibilidad).
- Comentarios en bloques `sh` de `docs/control-app.md`: `:71,72,74,76,78` (P4), `:160,162` (paso 8),
  `:263-265` (simulacro de revocación). En zsh sin `interactivecomments`, `done   # ...` pasa `#` y el resto
  como argumentos y el bucle falla.
- `:136-137`: `>"$tmp"` falla con `noclobber`.
- P2 (`:49-57`): la salida impresa del `jq` (la `Condition` con `arn:aws:logs:<región>:<cuenta>:...`) incluye el
  account ID; el aviso actual solo habla de la variable `key_arn`.
- `README.md:30-33`: Requisitos omite `node`, `python3` y `codex`, que `scripts/check.sh` exige en modo
  estricto (`available node` en `:84`, `available python3 && available codex` en `:93`).

### 4. Seguimientos de #29

- `host/core/bin/agent-host-idle-check:96-98,161`: `^[0-9]+$` acepta `0999`; `((last_activity < boot_time))`
  (`:106`) aborta con "value too great for base" bajo `set -e`, antes de escribir estado y publicar heartbeat;
  `failures`/`last_restart` (`:239`) y `hold_until` (`:163`, `[[ -gt ]]` también es aritmético) igual. `--argjson`
  con `0999` (`:253,258`) tampoco es JSON válido.
- `host/core/bin/agent-host-remote:66-69` (`hold_until`) y `:27-37` (`limit()`) imprimen el valor tal cual en el
  JSON de `status` (`:97-99`): `0999`/`030` producen JSON inválido.
- `host/core/provision:254-270` `clear_stale_hold` solo corre en el provisioning (cloud-init de primera vez).
  En un arranque posterior un `hold-until` vigente de la sesión anterior mantiene el host encendido hasta el
  fin del hold (≤ 12 h, `MAX_HOLD_SECONDS`) o `max_uptime`.
- `host/core/lib/common.sh:47-48`: dice que `btime` es "a fixed kernel value"; en realidad el kernel lo deriva del
  reloj de pared y cambia si el reloj se ajusta en salto (p. ej. chrony al arrancar).

### 5. Seguimientos de #30

- `host/agents/git/install.sh:13`: `$3 ~ /https?:\/\/(...)\.ubuntu\.com\/(ubuntu|ubuntu-ports)([ \t]|\/)/` no
  está anclada: `https://evil.test/https://ports.ubuntu.com/ubuntu-ports noble-updates/...` se acepta como Ubuntu.
- `host/core/lib/debpin.sh:14`: la segunda regex sí rechaza entradas que pasan la primera (`1:abc-1` → upstream
  `abc`; `1:-1` → upstream vacío). Ningún test la ejerce: `debpin_satisfied` igual devuelve 1 en esos casos
  porque el upstream no coincide con el pin, así que solo un test directo de `debpin_upstream` la detecta.

## Alcance

1. Guías de secretos sin `--value` (README, operations, envs/prod README, remote-start, módulo remote_start).
2. Reenvío de la señal en `agent-host-pipeline --user` + docs/comentarios.
3. Menores de #25 en `docs/control-app.md`, `tests/static/control-app.bats` y `README.md`.
4. #29: números con ceros a la izquierda, hold de un boot anterior, comentario de `btime`.
5. #30: anclar regex de origen; cubrir la segunda regex de `debpin_upstream`.
6. Tests y `tests/README.md`.

## Exclusiones

- Nada de Terraform: ningún `.tf`, tfvars ni recurso cambia. No se ejecuta Terraform ni AWS.
- No cambiar `clear_stale_hold` en `provision` (sigue siendo correcto en el primer boot), ni el formato de
  `hold-until`, ni los escritores del hold (`bin/agent-host cmd_hold`, `agent-host-remote cmd_hold`).
- No unificar `put_control_secret` con `put_agent_secret`: el de control queda restringido a sus dos nombres por
  diseño (#25) y sus tests existentes.
- No convertir comentarios de bloques `sh` en otras guías (`README.md:41-74`, `docs/operations.md:29-32,74,103`):
  no son pasos de secretos ni los menciona la issue. Queda como residual.
- No validar `idle.conf` (lo renderiza `provision` desde SSM; valores de Terraform sin ceros a la izquierda).
- No reemplazar `runuser` (invariante de `tests/static/repo-invariants.bats:119-122`) ni cambiar el timeout externo.
- No tocar `docs/operations.md:414` (`AWS_PROFILE=...` existente): fuera de alcance; no añadir nombres de perfil.

## Archivos

| Archivo | Cambio |
| --- | --- |
| `docs/operations.md` | `## Secrets`: helper `put_agent_secret` y uso; párrafo de timeouts del pipeline; sección Hold. |
| `README.md` | Paso 3 apunta al helper; Requisitos con `node`, `python3`, `codex` y `zsh` opcional. |
| `envs/prod/README.md` | Paso 3 apunta al helper. |
| `docs/remote-start.md` | Paso 2 y Rotation usan `put_agent_secret ... --generate`; copiar el token sin imprimirlo. |
| `modules/remote_start/README.md` | `## Token` apunta al helper. |
| `docs/control-app.md` | `rm -f` en vez de `rm -P` + texto; `>|`; comentarios fuera de bloques `sh`; aviso de account ID en P2. |
| `tests/fixtures/secrets/aws` (nuevo, ejecutable) | `aws` falso compartido para los helpers documentados. |
| `tests/static/secret-docs.bats` (nuevo) | Prohibiciones repo-wide, referencias al helper, bloques sin comentarios, ejecución de `put_agent_secret`. |
| `tests/static/control-app.bats` | Test del helper con el fake compartido, rutas reales, argv real, `noclobber`; asserts de `rm -P`/`>|`/P2. |
| `tests/static/repo-invariants.bats` | Test: Requisitos del README lista cada herramienta de `available` en `scripts/check.sh`. |
| `host/core/bin/agent-host-pipeline` | `mode_user` con job en grupo propio y trap de reenvío. |
| `host/core/lib/pipeline.sh` | Comentario de `:19-28` actualizado. |
| `tests/fixtures/pipeline/repo-template/bin/bootstrap.sh` | Modo `PIPELINE_BOOTSTRAP_BLOCK`. |
| `tests/core/pipeline.bats` | Test de reenvío de señal. |
| `host/core/lib/common.sh` | Comentario de `btime`; helper `agent_host_mtime`. |
| `host/core/bin/agent-host-idle-check` | Regex sin ceros a la izquierda; descartar hold de un boot anterior. |
| `host/core/bin/agent-host-remote` | Regex en `limit()` y `hold_until`; ignorar hold de un boot anterior en `status`. |
| `tests/core/idle-check.bats`, `tests/core/remote.bats` | Tests nuevos. |
| `host/agents/git/install.sh` | Regex anclada. |
| `host/core/lib/debpin.sh` | Comentario de la segunda validación. |
| `tests/core/setup.bats`, `tests/core/debpin.bats` | Tests nuevos. |
| `tests/README.md` | Cobertura nueva. |

## Pasos de implementación

Orden de commits al final. Después de cada paso: `make fmt` (si hay herramientas) y `make check`.

### Paso 1 — `aws` falso compartido: `tests/fixtures/secrets/aws`

Nuevo archivo ejecutable (`chmod +x`), `#!/usr/bin/env bash`, limpio para `shellcheck` y `shfmt` (`scripts/check.sh`
lo incluye por shebang). Contrato (variables de entorno que fija el test):

- `FAKE_AWS_LOG`: archivo donde se agrega `ok <Name> <len(Value)>` por llamada válida.
- `FAKE_AWS_PATHS`: archivo donde se agrega la ruta real del JSON (sin `file://`) **antes** de validar.
- `FAKE_AWS_NAMES`: regex Python (fullmatch) de nombres permitidos.
- `FAKE_AWS_VALUES`: regex Python (fullmatch) de valores permitidos (por defecto `.+`).
- `FAKE_AWS_RC`: código de salida final (por defecto 0).

Comportamiento exacto:

```bash
#!/usr/bin/env bash
# Fake `aws ssm put-parameter` for the documented secret helpers (docs/*.md).
# Records the real temporary file path, validates the JSON and the real argv,
# and never prints the value. No network, no AWS.
set -u
orig_args=("$@")
[ "${AWS_PAGER-unset}" = "" ] || exit 9
[ "${1-} ${2-}" = "ssm put-parameter" ] || exit 8
shift 2
path=""
query=""
output=""
while [ $# -gt 0 ]; do
	case $1 in
	--cli-input-json) path=${2-} ;;
	--query) query=${2-} ;;
	--output) output=${2-} ;;
	*) exit 8 ;;
	esac
	shift 2
done
[ "$query" = Version ] && [ "$output" = text ] || exit 8
case $path in
file://*) path=${path#file://} ;;
*) exit 8 ;;
esac
printf '%s\n' "$path" >>"$FAKE_AWS_PATHS"
python3 -I - "$path" "$FAKE_AWS_LOG" "$FAKE_AWS_NAMES" "${FAKE_AWS_VALUES:-.+}" "${orig_args[@]}" <<'PY' || exit 7
import json, os, re, stat, sys
path, log, names, values = sys.argv[1:5]
argv = sys.argv[5:]
assert argv[:2] == ["ssm", "put-parameter"] and "--cli-input-json" in argv
info = os.stat(path)
assert stat.S_IMODE(info.st_mode) == 0o600 and info.st_uid == os.getuid()
data = json.load(open(path))
assert set(data) == {"Name", "Type", "KeyId", "Overwrite", "Value"}
assert data["Type"] == "SecureString" and data["KeyId"] == "alias/agent-host"
assert data["Overwrite"] is True
assert re.fullmatch(names, data["Name"])
value = data["Value"]
assert re.fullmatch(values, value)
assert not any(value in arg for arg in argv)
with open(log, "a") as handle:
    handle.write("ok %s %d\n" % (data["Name"], len(value)))
PY
echo 2
exit "${FAKE_AWS_RC:-0}"
```

Notas: `*) exit 8` en el bucle rechaza cualquier flag extra (p. ej. un `--value` reintroducido). El assert de
`argv[:2]` demuestra que Python recibe el argv real (ya no es hueco).

### Paso 2 — Helper genérico en `docs/operations.md` (`## Secrets`, hoy `:120-139`)

Reemplazar el párrafo "Set real values outside the repo:" y el bloque `aws ssm put-parameter ... --value '<pat>'`
por (inglés, como el resto de `docs/`):

- Texto: los valores se escriben en un archivo temporal privado (`umask 077`, `mktemp`), el CLI lo lee con
  `--cli-input-json file://`, se borra con `rm -f` en cuanto el CLI vuelve (también al interrumpir), con
  `AWS_PAGER=""`, y solo se imprime el número de versión. El valor nunca va a argv, al historial ni a la
  terminal (la entrada se pide sin eco). Funciona en zsh (macOS) y bash (Linux), también con `noclobber`.
  No usar `set -x`. Para `/agent-host/control/*` usar `put_control_secret` de `docs/control-app.md`.
- Valores tecleados/pegados: solo letras, dígitos y `._+/=-`, de 8 a 4096 caracteres (los tokens de GitHub,
  Anthropic, OpenAI y Claude cumplen), así el JSON no necesita escapes. Para otra contraseña usar `--generate`.
- Bloque exacto (sin ningún `#` dentro):

```sh
put_agent_secret() (
  umask 077
  name=$1
  case $name in
  /agent-host/common/gh_token | /agent-host/common/claude_code_oauth_token) ;;
  /agent-host/common/anthropic_api_key | /agent-host/common/openai_api_key) ;;
  /agent-host/remote-start/token) ;;
  /agent-host/runtime/*/*)
    [[ "$name" =~ ^/agent-host/runtime/[a-z0-9-]+/[a-z0-9_]+$ ]] || { echo 'unknown parameter' >&2; exit 2; }
    ;;
  *) echo 'unknown parameter' >&2; exit 2 ;;
  esac
  case ${2-} in
  --generate)
    value=$(openssl rand -hex 32) || exit 1
    [[ "$value" =~ ^[0-9a-f]{64}$ ]] || { echo 'openssl failed' >&2; exit 1; }
    ;;
  --placeholder) value=REPLACE_ME ;;
  '')
    printf 'Value for %s (input hidden): ' "$name" >&2
    IFS= read -rs value || { printf '\n' >&2; echo 'no value read' >&2; exit 1; }
    printf '\n' >&2
    [[ "$value" =~ ^[A-Za-z0-9._+/=-]+$ ]] || { echo 'empty value or unsupported characters' >&2; exit 1; }
    [ "${#value}" -ge 8 ] && [ "${#value}" -le 4096 ] || { echo 'value length must be 8 to 4096' >&2; exit 1; }
    [ "$value" != REPLACE_ME ] || { echo 'use --placeholder' >&2; exit 1; }
    ;;
  *) echo 'usage: put_agent_secret NAME [--generate | --placeholder]' >&2; exit 2 ;;
  esac
  tmp=$(mktemp) || exit 1
  trap 'rm -f -- "$tmp"' EXIT
  trap 'exit 130' INT TERM HUP
  printf '{"Name":"%s","Type":"SecureString","KeyId":"alias/agent-host","Overwrite":true,"Value":"%s"}' \
    "$name" "$value" >|"$tmp"
  rc=0
  AWS_PAGER="" aws ssm put-parameter --cli-input-json "file://$tmp" --query Version --output text || rc=$?
  rm -f -- "$tmp"
  exit "$rc"
)
```

Requisitos de forma (el test los usa): la primera línea es exactamente `put_agent_secret() (` y la última
`)` sola (con la indentación que tenga el bloque); ninguna otra línea del helper es solo `)`. Sin intervalos
`{n,m}` con m > 255.

- A continuación, un segundo bloque de uso (sin comentarios):

```sh
put_agent_secret /agent-host/common/gh_token
put_agent_secret /agent-host/remote-start/token --generate
unset -f put_agent_secret
```

  y prosa: "The first command asks for the PAT without echo; paste it and press Enter. Runtime secrets use
  `/agent-host/runtime/<runtime>/<secret>`; for a password nobody types (e.g. the runtime daemon password)
  prefer `--generate`. `--placeholder` puts `REPLACE_ME` back (revocation). Verify without revealing:" seguido
  de un bloque (sin comentarios):

```sh
AWS_PAGER="" aws ssm get-parameter --with-decryption --name /agent-host/common/gh_token \
  --query "[Parameter.Name, Parameter.Version, length(Parameter.Value), Parameter.Value == 'REPLACE_ME']" \
  --output text
```

- Conservar sin cambios el párrafo "Always pass `--key-id alias/agent-host`..." (el helper lo hace) y el resto de
  la sección (`make provision`, rutas vigiladas, rotación del PAT).

### Paso 3 — Resto de guías

- `README.md` paso 3 (`:56-66`, español): sustituir el bloque por:
  "Define una vez en tu shell el helper `put_agent_secret` de
  [docs/operations.md](docs/operations.md#secrets) (archivo temporal privado; el valor no pasa por argv, el
  historial ni la terminal) y ejecuta:" + bloque `sh` con `put_agent_secret /agent-host/common/gh_token` (sin
  comentarios). Mantener el resto del paso (contraseña del runtime, agentes, remote start, refrescar y provisionar).
- `envs/prod/README.md` paso 3 (`:25-34`): igual, en español; conservar la línea "Rutas: ...".
- `docs/remote-start.md`:
  - paso 2: "A human sets the real token with the `put_agent_secret` helper from
    [operations.md](operations.md#secrets) (the value never reaches argv, history or the terminal):" + bloque
    `put_agent_secret /agent-host/remote-start/token --generate`.
  - nuevo texto en el paso 4 (o 3b): copiar el token al portapapeles sin imprimirlo:

```sh
AWS_PAGER="" aws ssm get-parameter --with-decryption --name /agent-host/remote-start/token \
  --query Parameter.Value --output text | tr -d '\n' | pbcopy
```

    "Paste it in the Shortcut header, then clear the clipboard with `pbcopy </dev/null`."
  - `## Rotation`: "Run `put_agent_secret /agent-host/remote-start/token --generate` again." en vez de
    "Write a new value with `put-parameter --overwrite`".
- `modules/remote_start/README.md` `## Token` (`:22-34`): "Set the real value with the `put_agent_secret`
  helper from [docs/operations.md](../../docs/operations.md#secrets):" + bloque
  `put_agent_secret /agent-host/remote-start/token --generate`. "Rotate by running it again." (mantener el resto).
- `modules/host/README.md:76`: sin cambio obligatorio; opcional añadir "(see the `put_agent_secret` helper in
  `docs/operations.md`)". No contiene `--value`.

### Paso 4 — `docs/control-app.md` (menores)

- P2 (`:55-57`): añadir tras el párrafo existente la frase exacta:
  "The printed condition also contains the account ID inside the log group ARN: do not paste it anywhere either."
- P4 (`:68-79`): quitar los `# ...` del bloque. Antes del bloque, en prosa: "Expected: `get-function` fails with
  `ResourceNotFoundException`, `get-role` with `NoSuchEntity`, and the three listing commands print nothing."
- Paso 7 (`:108-152`):
  - texto `:110-112`: "...that is deleted with `rm -f` as soon as the CLI returns." (sin `rm -P`).
  - helper: `trap 'rm -f -- "$tmp"' EXIT`; `printf ... >|"$tmp"`; `rm -f -- "$tmp"` tras el CLI.
  - texto `:148-152`: reemplazar la frase de `rm -P` por: "`>|` writes even with `noclobber` set (`mktemp`
    already created the file). Nothing overwrites the bytes before deletion: `rm -P` has no effect on current
    macOS and SSD/APFS do not guarantee overwrites; the file lives for milliseconds with mode 0600 inside the
    user's temporary directory."
- Paso 8 (`:155-166`): quitar `   # /agent-host/control/<p>  2  64  False` y `   # KeyId alias/agent-host` del bloque;
  añadir en prosa: "Each loop line prints `/agent-host/control/<p>  <version>  64  False`; the table shows
  `KeyId` `alias/agent-host` for both." (mantener "The last column is `True`..." ).
- Simulacro de revocación (`:262-269`): bloque sin comentarios; prosa antes: "The first command breaks new
  links, the second logs the phone out within 5 minutes and the third sets a fresh token to link again."
- Ningún bloque `sh` del archivo debe contener `#` precedido de inicio de línea o espacio.

### Paso 5 — `README.md` Requisitos (`:30-33`)

Reemplazar el tercer bullet por (español):
"- `bats`, `shellcheck`, `tflint`, `trivy`, `checkov`, `shfmt`, `gitleaks`, `node` (test DOM de la PWA),
`python3` (tests y validación de Codex) y el CLI `codex` (valida `.codex/`) para el gate completo; `make check`
avisa cuáles faltan y `make check-strict` falla si falta alguno. `zsh` es opcional: si está instalado, los tests
ejecutan también ahí los helpers de secretos documentados."
(Mantener "Terraform 1.11.x" en el primer bullet.)

### Paso 6 — Reenvío de señal: `host/core/bin/agent-host-pipeline`

Antes de `mode_user` añadir:

```bash
# runuser starts a new session and forwards SIGTERM only to this shell, and bash
# defers traps while a foreground child runs. The refresh therefore runs as a
# background job in its own process group (set -m) and INT/TERM/HUP are passed
# on to that group: the running step stops through its own timeout
# (_pipeline_abort), the refresh lock closes and nothing is left behind.
_user_job=''
_user_abort() {
	trap '' INT TERM HUP
	if [[ -n "$_user_job" ]]; then
		kill -TERM -- "-$_user_job" 2>/dev/null || true
		wait "$_user_job" 2>/dev/null || true
	fi
	exit 130
}
```

Y en `mode_user`, reemplazar `pipeline_install "$HOME" || rc=$?` (`:85`) por:

```bash
	trap _user_abort INT TERM HUP
	set -m
	pipeline_install "$HOME" <&0 &
	_user_job=$!
	set +m
	wait "$_user_job" || rc=$?
	_user_job=''
	trap - INT TERM HUP
```

(`pipeline_prereqs` sigue antes, fuera del trap; su `_pipeline_run` ya maneja señales.) No cambiar
`mode_provision`, el `timeout -k 10s`, `runuser` ni `env -i`. Mapear rc: 130 cae en `*) return 1` de
`mode_provision` (sin cambio).

`host/core/lib/pipeline.sh:19-28`: reescribir el comentario: mantener la explicación de `_pipeline_run` y Ctrl-C;
sustituir "It does not cover the outer timeout ... (rc 3)." por "The outer timeout of `agent-host-pipeline
--provision` is covered by `mode_user`, which runs the refresh in its own process group and forwards the
signal that runuser passes to it." Mantener la frase del lock fd.

`docs/operations.md:384-393`: sustituir desde "The outer 600 s limit of provision is not expected to fire..." hasta
"...without corrupting anything." por: "The outer 600 s limit of provision is not expected to fire, because the
inner budget stays below it. If it fires, `runuser` passes SIGTERM to the top-level `--user` shell, which runs the
refresh in its own process group and forwards the signal there: the running step stops, the lock is released and
the next refresh runs normally." Mantener la frase de comandos Git cortos y lo que sigue.

### Paso 7 — Fixture y test del reenvío

`tests/fixtures/pipeline/repo-template/bin/bootstrap.sh`: justo después de `set -euo pipefail` añadir:

```bash
# Signal tests: publish this PID and block until killed.
if [[ -n "${PIPELINE_BOOTSTRAP_BLOCK:-}" ]]; then
	printf '%s\n' "$$" >"$PIPELINE_STATE/bootstrap.pid"
	exec sleep 300
fi
```

### Paso 8 — #29: `host/core/lib/common.sh`

- Comentario `:47-48` →
  "# Boot epoch. /proc/stat btime is the kernel's wall-clock boot time: stable between calls, but recomputed
  # if the clock is stepped (e.g. chrony correcting the time early in boot). `uptime -s` is derived from
  # now - /proc/uptime and may jitter by a second between calls."
- Nuevo helper tras `agent_host_boot_id`:

```bash
# Modification epoch of a file: GNU stat on the host, BSD stat in local tests.
agent_host_mtime() {
	local value
	value=$(stat -c %Y -- "$1" 2>/dev/null || stat -f %m -- "$1" 2>/dev/null || true)
	[[ "$value" =~ ^[1-9][0-9]{0,11}$ ]] || return 1
	printf '%s\n' "$value"
}
```

### Paso 9 — #29: `host/core/bin/agent-host-idle-check`

- Tras leer `state.json` (`:96-98`):

```bash
# Decimal without leading zeros: bash arithmetic reads "0999" as octal and the
# tick would abort under set -e before writing state or the heartbeat.
uint_re='^(0|[1-9][0-9]{0,11})$'
[[ "$last_activity" =~ $uint_re ]] || last_activity=$boot_time
[[ "$failures" =~ $uint_re ]] || failures=0
[[ "$last_restart" =~ $uint_re ]] || last_restart=0
```

- Hold (`:156-161`):

```bash
hold_until=0
hold_file="${AGENT_HOST_STATE_DIR}/hold-until"
if [[ -f "$hold_file" ]]; then
	hold_until=$(cat "$hold_file" 2>/dev/null || printf '0')
	# provision clears the hold only on the first boot. A hold written before
	# this boot must not keep a restarted host alive; one written after the
	# boot but before the first tick is kept (mtime, not the state boot_id).
	if [[ "$boot_time_known" == 1 ]] && hold_mtime=$(agent_host_mtime "$hold_file") &&
		((hold_mtime < boot_time)); then
		log info 'discarding a hold from a previous boot'
		rm -f "$hold_file"
		hold_until=0
	fi
fi
[[ "$hold_until" =~ $uint_re ]] || hold_until=0
```

- Cabecera (`:4-14`): añadir "A hold written before the current boot is discarded." junto al párrafo de boot.

### Paso 10 — #29: `host/core/bin/agent-host-remote`

- `limit()` (`:32`): `^[0-9]+$` → `^(0|[1-9][0-9]{0,5})$`.
- `cmd_status` (`:65-69`):

```bash
	local hold_file="${AGENT_HOST_STATE_DIR}/hold-until" real_boot hold_mtime
	if [[ -f "$hold_file" ]]; then
		hold_until=$(head -c 32 "$hold_file" 2>/dev/null | tr -d '[:space:]' || true)
		# Same rule as the idle watcher; status never deletes it.
		if real_boot=$(agent_host_boot_time) && hold_mtime=$(agent_host_mtime "$hold_file") &&
			((hold_mtime < real_boot)); then
			hold_until=0
		fi
	fi
	[[ "$hold_until" =~ ^(0|[1-9][0-9]{0,11})$ ]] || hold_until=0
```

  Importante: usar `agent_host_boot_time` (que falla si no se conoce) y **no** la función local `boot_time`, que
  devuelve `now` como respaldo y haría parecer viejo cualquier hold.
- `docs/operations.md` sección `### Hold` (`:72-80`): añadir "A hold does not survive a stop: the watcher discards
  a hold file written before the current boot."

### Paso 11 — #30

- `host/agents/git/install.sh:11-14`:

```bash
	apt-cache madison "$1" | awk -F'|' '
 {gsub(/^[ \t]+|[ \t]+$/, "", $2)
  sub(/^[ \t]+/, "", $3)
  ok = ($3 ~ /^https?:\/\/([a-z0-9.-]+\.)?(archive|security|ports)\.ubuntu\.com\/(ubuntu|ubuntu-ports)([ \t]|\/)/)
  print $2 "\t" ok}'
```

  y el comentario de `git_offers`: "Versions offered for a package with an Ubuntu-only flag per line; the URL
  field must start with the Ubuntu archive."
- `host/core/lib/debpin.sh:13-14`: comentario sobre la segunda comprobación:
  "# After removing the epoch and the revision the upstream must still be non-empty and start with a digit
  # (rejects 1:abc-1 or 1:-1, which pass the first check)."

## Pruebas (bats; usar `run !` para negativas, nunca `! cmd` suelto a mitad de test)

### `tests/static/secret-docs.bats` (nuevo)

Cabecera: `#!/usr/bin/env bats`, `bats_require_minimum_version 1.5.0`, `setup()` con `REPO_ROOT` y `cd`.
Helper de archivo: `comment_lines() { awk '/^[[:space:]]*```(sh|bash)[[:space:]]*$/ {f=1; next} /^[[:space:]]*```/ {f=0} f && /(^|[[:space:]])#/ {print FILENAME ":" FNR ": " $0}' "$@"; }`.

1. `@test "no guide or script passes a secret with --value or reads JSON from /dev/stdin"`:
   - `run git grep --untracked -nE -e '--value' -- . ':(exclude).claude/plans' ':(exclude)tests'`;
     `offending=$(printf '%s\n' "$output" | grep -v 'systemctl show .*--value' | grep -v '^$' || true)`;
     `[ -z "$offending" ]`; además `[[ "$output" == *'systemctl show'* ]]` (el grep sí ve el repo).
   - `run git grep --untracked -nF -e 'file:///dev/stdin' -- . ':(exclude).claude/plans' ':(exclude)tests'`;
     `[ "$status" -eq 1 ]`.
2. `@test "secret guides use the documented helpers instead of inline put-parameter"`:
   - para `README.md envs/prod/README.md docs/remote-start.md modules/remote_start/README.md`:
     `grep -qF 'put_agent_secret' "$f"` y `run grep -c 'aws ssm put-parameter' "$f"` → `[ "$output" = 0 ]`.
   - `docs/operations.md`: `[ "$(grep -c 'aws ssm put-parameter' docs/operations.md)" -eq 1 ]` (la del helper),
     `grep -qF 'put_agent_secret() (' docs/operations.md`.
   - `grep -qF 'put_agent_secret /agent-host/remote-start/token --generate' docs/remote-start.md`.
3. `@test "pasteable shell blocks in the secret guides have no comments"`:
   - autotest del detector: `printf '```sh\nfoo   # bar\n```\n' >"$BATS_TEST_TMPDIR/s.md"`; `run comment_lines "$BATS_TEST_TMPDIR/s.md"`; `[ -n "$output" ]`.
   - `run comment_lines docs/control-app.md docs/remote-start.md`; `[ "$status" -eq 0 ]`; `[ -z "$output" ]`.
   - helper extraído (ver test 4) sin `#`: `run grep -n '#' "$helper"`; `[ "$status" -eq 1 ]`.
4. `@test "put_agent_secret works in bash and zsh without argv, pager, clobbering or leftovers"`:
   - `skip` si faltan `openssl` o `python3`.
   - `helper="$BATS_TEST_TMPDIR/helper.sh"`; `awk '/^ *put_agent_secret\(\) \($/,/^ *\)$/' docs/operations.md >"$helper"`;
     `[ -s "$helper" ]`; `grep -q 'put-parameter' "$helper"`; `grep -qF '>|"$tmp"' "$helper"`;
     `[ "$(grep -c '' "$helper")" -ge 30 ]` (no se cortó en un `)` intermedio).
   - `mkdir -p "$BATS_TEST_TMPDIR/bin"`; `cp tests/fixtures/secrets/aws "$BATS_TEST_TMPDIR/bin/aws"`;
     `export PATH="$BATS_TEST_TMPDIR/bin:$PATH" FAKE_AWS_LOG=... FAKE_AWS_PATHS=...`;
     `export FAKE_AWS_NAMES='/agent-host/(common/(gh_token|claude_code_oauth_token|anthropic_api_key|openai_api_key)|remote-start/token|runtime/[a-z0-9-]+/[a-z0-9_]+)'`.
   - función local `no_leftovers() { [ -s "$FAKE_AWS_PATHS" ] || return 1; while IFS= read -r p; do [ ! -e "$p" ] || return 1; done <"$FAKE_AWS_PATHS"; }`.
   - `shells=(bash)`; añadir `zsh` si existe. Para cada `$sh`, vaciando `FAKE_AWS_LOG`/`FAKE_AWS_PATHS` antes de cada caso:
     a. Prompt: `secret=fake-token-for-tests-0000` (sin forma de token real; gitleaks escanea los tests).
        `run "$sh" -c 'source "$1"; put_agent_secret /agent-host/common/gh_token' _ "$helper" <<<"$secret"`;
        `[ "$status" -eq 0 ]`; `[ "${lines[-1]}" = 2 ]` (o `[[ "$output" == *2 ]]`);
        `[[ "$output" != *"$secret"* ]]`; `grep -qxF "ok /agent-host/common/gh_token ${#secret}" "$FAKE_AWS_LOG"`; `no_leftovers`.
     b. `--generate` en `/agent-host/remote-start/token` → status 0, `output = 2`, log `... 64`, `no_leftovers`.
     c. `--placeholder` en `/agent-host/runtime/paseo/daemon_password` → log `... 10`, `no_leftovers`.
     d. `noclobber`: `run "$sh" -c 'set -o noclobber; source "$1"; put_agent_secret /agent-host/remote-start/token --generate' _ "$helper"` → status 0, log `... 64`, `no_leftovers`.
     e. `FAKE_AWS_RC=255` con `--generate` → `[ "$status" -ne 0 ]`, `no_leftovers`.
5. `@test "put_agent_secret rejects unknown names, bad values and bad usage before calling aws"`:
   misma preparación; para cada shell, cada caso con `[ "$status" -eq N ]` y `[ ! -s "$FAKE_AWS_PATHS" ]` y `[ ! -s "$FAKE_AWS_LOG" ]`:
   - nombres → 2: `/agent-host/control/token`, `/agent-host/runtime/../x`, `/agent-host/runtime/Paseo/x`,
     `/agent-host/common/other`, `/etc/x`.
   - uso → 2: `put_agent_secret /agent-host/common/gh_token --bogus`.
   - valores por prompt → 1: `'bad"value-123'`, `'with space 123'`, `abc` (corto), `REPLACE_ME`, entrada vacía
     (`<<<''`), y EOF sin datos (`</dev/null`). Para los de valor, además `[[ "$output" != *'bad"value'* ]]`.

### `tests/static/control-app.bats`

- `@test "activation docs never print or inline secrets"` (`:212-231`): quitar `grep -qF 'rm -P --' "$f"`; añadir
  `run grep -nF 'rm -P' "$f"` → `[ "$status" -eq 1 ]`; `grep -qF 'rm -f -- "$tmp"' "$f"`; `grep -qF '>|"$tmp"' "$f"`;
  `grep -qF 'The printed condition also contains the account ID' "$f"`. El resto igual.
- `@test "documented secret helper works in bash and zsh without argv, pager or leftovers"` (`:253-332`), renombrar a
  "...without argv, pager, clobbering or leftovers":
  - borrar el heredoc del `aws` falso; `cp tests/fixtures/secrets/aws "$BATS_TEST_TMPDIR/bin/aws"`;
    `FAKE_AWS_NAMES='/agent-host/control/(token|session_key)'`, `FAKE_AWS_VALUES='[0-9a-f]{64}|REPLACE_ME'`,
    `FAKE_AWS_PATHS` además de `FAKE_AWS_LOG`.
  - quitar `tmpdir`/`TMPDIR` y todas las comprobaciones `ls -A`; usar `no_leftovers` (misma definición que arriba,
    definida en el test) tras: los dos `put_control_secret`, `--placeholder`, `FAKE_AWS_RC=255`.
  - caso de nombre desconocido: `[ "$status" -eq 2 ]`, `[ ! -s "$FAKE_AWS_LOG" ]`, `[ ! -s "$FAKE_AWS_PATHS" ]`.
  - nuevo caso `noclobber`: `run "$sh" -c 'set -o noclobber; source "$1"; put_control_secret /agent-host/control/token' _ "$helper"`
    → status 0, `output = 2`, log `ok /agent-host/control/token 64`, `no_leftovers`.

### `tests/static/repo-invariants.bats`

`@test "README requirements list every tool the strict gate requires"`:
```bash
	section=$(awk '/^## Requisitos/ {f=1; next} /^## / {f=0} f' README.md)
	[ -n "$section" ]
	tools=$(grep -oE 'available [a-z0-9]+' scripts/check.sh | awk '{print $2}' | sort -u)
	[[ "$tools" == *node* ]]
	for tool in $tools; do
		if [ "$tool" = terraform ]; then
			[[ "$section" == *Terraform* ]] || { echo "missing Terraform"; return 1; }
		else
			[[ "$section" == *"\`$tool\`"* ]] || { echo "missing $tool"; return 1; }
		fi
	done
```

### `tests/core/pipeline.bats`

`@test "user mode forwards a termination signal to the running step and releases the lock"`:
```bash
 printf 'AGENTS_PIPELINE_REPO=MekiLabs/agents-pipeline\n' > "$TEST_TMP/etc/versions.env"
 export PATH="$TEST_TMP/rootbin:$PATH" AGENT_HOST_ETC="$TEST_TMP/etc" PIPELINE_GETENT_HOME="$HOME"
 export PIPELINE_BOOTSTRAP_BLOCK=1
 "$ENTRY" --user >"$TEST_TMP/user.log" 2>&1 3>&- &
 entry=$!
 for _ in $(seq 100); do [ -s "$PIPELINE_STATE/bootstrap.pid" ] && break; sleep 0.1; done
 step=$(cat "$PIPELINE_STATE/bootstrap.pid")
 [[ "$step" =~ ^[1-9][0-9]*$ ]]
 HOLDER=$step
 kill -0 "$step"
 kill -TERM "$entry"
 rc=0; wait "$entry" || rc=$?
 [ "$rc" -eq 130 ]
 for _ in $(seq 100); do kill -0 "$step" 2>/dev/null || break; sleep 0.1; done
 run ! kill -0 "$step"
 run python3 -I -c 'import fcntl, sys
f = open(sys.argv[1], "w")
fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)' "$HOME/.meki-pipeline/.agent-host-refresh.lock"
 [ "$status" -eq 0 ]
```
Notas: sin `sleep` fijos; solo esperas acotadas por condición (≤ 10 s). `3>&-` evita que bats espere al proceso de
fondo. `HOLDER=$step` hace que `teardown` lo mate si el test falla antes. Control negativo (verificado con la
réplica): sin el cambio, `rc` es 143 y `step` sigue vivo. El test existente "a termination signal stops the running
child..." y el de "user mode refuses root..." no cambian.

### `tests/core/idle-check.bats` (después de la definición de `INACTIVE`, `:277`)

1. `@test "leading-zero or oversized numbers in state are discarded instead of aborting the tick"`:
   `INACTIVE`; `AGENT_HOST_NOW=$((1699990000 + 960))`;
   `printf '{"last_activity":"0999","failures":"08","last_restart":"09"}' >state.json`; `printf '0999\n' >hold-until`;
   `run "$CHECK"`; `[ "$status" -eq 0 ]`; `state '.last_activity'` = `1699990000`; `.idle_seconds` = `960`;
   `.hold_until` = `0`; `.failures` = `0`; `.last_restart` = `0`.
   Segunda vuelta: `printf '{"last_activity":1234567890123}'` (13 dígitos) → `.last_activity` = `1699990000`.
2. `@test "a hold written before this boot is discarded and removed"`:
   `INACTIVE`; `AGENT_HOST_NOW=$((1699990000 + 3000))`; `printf '%s\n' "$((AGENT_HOST_NOW + 3600))" >hold-until`;
   `touch -t 202301010000 "$AGENT_HOST_STATE_DIR/hold-until"` (anterior a `AGENT_HOST_BOOT_TIME`);
   `run "$CHECK"`; status 0; `.decision` = `shutdown`; `.reason` = `idle`; `.hold_until` = `0`;
   `[ ! -e "$AGENT_HOST_STATE_DIR/hold-until" ]`.
3. `@test "a hold written after boot survives a boot id change before the first tick"`:
   `AGENT_HOST_BOOT_ID=boot-new`; state `{"boot_id":"boot-old","last_activity":1699990100}`;
   `AGENT_HOST_NOW=$((1699990000 + 3000))`; hold fresco (`mtime` actual > boot) con `AGENT_HOST_NOW + 3600`;
   `run "$CHECK"`; `.reason` = `hold`; `[ -e .../hold-until ]`.
   (Los tests existentes con hold siguen pasando: el mtime real es posterior a `AGENT_HOST_BOOT_TIME` de 2023.)

### `tests/core/remote.bats`

`@test "status ignores a hold from a previous boot and never emits leading-zero numbers"`:
- hold `1700003600` fresco → `jq -r .hold_until` = `1700003600`.
- `touch -t 202301010000` → `.hold_until` = `0` y `[ -e "$AGENT_HOST_STATE_DIR/hold-until" ]` (status no borra).
- `printf '0999\n'` → `echo "$output" | jq -e . >/dev/null` y `.hold_until` = `0`.
- `printf 'IDLE_LIMIT_MIN=045\n' >"$AGENT_HOST_ETC/idle.conf"` → `jq -e '.limits.idle_limit_min == 30'`.

### `tests/core/setup.bats`

`@test "Git installer requires the Ubuntu archive at the start of the origin URL"`:
- `git_installer_fakes`; `SETUP_GIT_ORIGIN='evil.test/https://ports.ubuntu.com' git_install_run` → status 1;
  `run ! grep -q '^install ' "$SETUP_APT_CALLS"`.
- `SETUP_GIT_ORIGIN='evil.test/?x=https://archive.ubuntu.com' git_install_run` → status 1; sin `install`.
- Control positivo: `SETUP_GIT_ORIGIN=us.archive.ubuntu.com git_install_run` → status 0 y
  `grep -Fxq 'install -y --no-install-recommends git=1:2.43.0-1ubuntu7.4 git-man=1:2.43.0-1ubuntu7.4' "$SETUP_APT_CALLS"`.
Control negativo: con la regex sin anclar el primer caso instala (el test falla).

### `tests/core/debpin.bats`

`@test "debpin_upstream normalises the epoch and requires a numeric upstream after stripping"`:
```bash
 [ "$(debpin_upstream 1:2.43.0-1ubuntu7.4)" = 1:2.43.0 ]
 [ "$(debpin_upstream 2.43.0-1)" = 0:2.43.0 ]
 [ "$(debpin_upstream 01:2.43.0)" = 1:2.43.0 ]
 [ "$(debpin_upstream 1:2:3-1)" = 1:2:3 ]
 for v in 1:abc-1 1:-1 1:x2.43.0-1 1:.5-1; do
  run ! debpin_upstream "$v"
 done
```
Control de mutación (el coder lo comprueba localmente y lo informa, sin commitear): comentar la segunda regex hace
fallar `run ! debpin_upstream 1:abc-1`.

### `tests/README.md`

Añadir `tests/static/secret-docs.bats` (guías sin `--value`, bloques sin comentarios, `put_agent_secret` ejecutado en
bash y zsh con `tests/fixtures/secrets/aws`) y actualizar las líneas de control-app (fake compartido, `noclobber`,
rutas reales), pipeline (reenvío de señal), idle-check (ceros a la izquierda, hold de un boot anterior) y remote.

## Comprobaciones

- `make fmt` y `make check` en cada commit; `make check-strict` al final (lo ejecuta también el reviewer).
- Locales específicas: `bats tests/static/secret-docs.bats tests/static/control-app.bats tests/static/repo-invariants.bats`,
  `bats tests/core/pipeline.bats tests/core/idle-check.bats tests/core/remote.bats tests/core/setup.bats tests/core/debpin.bats`.
- `git grep -nE -e '--value' -- . ':(exclude).claude/plans' ':(exclude)tests'` → solo `systemctl show`.
- `git grep -nE '/Users/|AWS_PROFILE=[A-Za-z]' -- <archivos nuevos o modificados>` → nada nuevo.
- Entorno local macOS: requiere bash ≥ 4.1 y GNU `timeout` en PATH (ya necesarios para los tests existentes); zsh
  opcional. Informar herramientas omitidas.

## Criterios de aceptación

- [ ] Ninguna guía ni script del repo usa `--value` para secretos ni `file:///dev/stdin`; `secret-docs.bats` lo
  garantiza repo-wide (excepciones: `systemctl show ... --value`, planes y tests).
- [ ] README, `envs/prod/README.md`, `docs/remote-start.md` y `modules/remote_start/README.md` usan
  `put_agent_secret`; el helper se ejecuta en bash y zsh con fake `aws`: sin valor en argv ni en la salida, 0600,
  sin restos (por ruta real), con `noclobber`, con fallo del CLI y rechazando nombres/valores inválidos sin llamar a AWS.
- [ ] Un SIGTERM al shell `--user` termina con rc 130, detiene el paso en curso y libera el lock (test); comentario
  de `pipeline.sh` y `docs/operations.md` actualizados.
- [ ] `docs/control-app.md` sin `rm -P`, con `>|`, sin comentarios en bloques `sh`, con aviso de account ID en P2; test
  de control-app mide restos por ruta real y argv real.
- [ ] README Requisitos lista `node`, `python3` y `codex` (test contra `scripts/check.sh`).
- [ ] `state.json`/`hold-until` con `0999` no abortan el tick; `agent-host-remote status` siempre emite JSON válido.
- [ ] Un hold escrito antes del boot actual se descarta (watcher lo borra, status lo ignora); uno escrito tras el boot
  se respeta aunque `state.json` sea del boot anterior.
- [ ] Comentario de `btime` corregido.
- [ ] Regex de origen anclada (test con URL que contiene la de Ubuntu en medio).
- [ ] `debpin_upstream` cubierto en la segunda validación con tests sensibles a su eliminación.
- [ ] `make check-strict` verde.

## IAM / SG / secretos (blast radius)

- IAM: ninguno. Sin cambios en roles, políticas ni permisos.
- Security groups: ninguno. Sin ingress (el invariante sigue).
- Secretos: no se crea, lee ni cambia ningún secreto. Las guías **reducen** exposición: el valor ya no pasa por argv
  (`ps`), historial de shell ni terminal. Riesgo residual documentado: el archivo temporal vive milisegundos con 0600
  en el `TMPDIR` del usuario y no se sobrescribe antes de borrarse. Los tests usan valores falsos sin forma de token
  real (gitleaks) y un `aws` falso; nunca contactan AWS.
- El helper restringe nombres a una lista blanca (`/agent-host/control/*` excluido) y fuerza `KeyId alias/agent-host`
  y `Overwrite`, alineado con #17 (corrige además `modules/remote_start/README.md`, que omitía `--key-id`).
- Pipeline: el reenvío solo envía SIGTERM al grupo de procesos propio del usuario `agent`; no añade privilegios.

## Costos y apagado

- Costo: 0. Sin recursos nuevos, sin NAT, EIP ni nada siempre encendido.
- Apagado: mejora. Un hold de una sesión anterior ya no mantiene encendido un host reiniciado (antes hasta 12 h, del
  orden de 1 USD en `m7g.large`). Un `state.json` con ceros a la izquierda ya no aborta cada tick del watcher (antes no
  se evaluaban ni idle ni `max_uptime` y solo quedaba la red heartbeat). `max_uptime`, pin, boot grace y la red
  heartbeat (`lambda/stop.py`) no cambian.
- El reenvío de señal libera antes el lock del pipeline; no afecta al apagado.

## Riesgos

- `set -m` en un script no interactivo: verificado sin mensajes ni efectos en bash 5.2; en el host (Ubuntu 24.04, bash
  5.2) no hay TTY bajo `runuser` en provisioning. Si alguien ejecuta `--user` a mano en una terminal, el job en segundo
  plano no lee de la TTY (`GIT_TERMINAL_PROMPT=0`, `GH_PROMPT_DISABLED=1`), así que no hay SIGTTIN.
- Ventana de microsegundos entre `&` y `_user_job=$!`: una señal ahí sale con 130 sin reenviar; el paso queda acotado
  por sus propios timeouts (comportamiento anterior).
- Hold por mtime: si el reloj se ajusta hacia adelante después de escribir el hold (salto de NTP tardío), `btime` crece
  y un hold muy reciente puede parecer anterior al boot y descartarse; en EC2 el ajuste ocurre al principio del arranque,
  antes de que SSM esté disponible para escribir holds. Antes del primer tick (≤ 2 min, `OnBootSec=2min`) el archivo
  viejo sigue en disco, pero `status` ya lo ignora.
- Cambio de comportamiento: `make hold` ya no sobrevive a `make down`/`make up`. Documentado en `docs/operations.md`.
- Valores tecleados con caracteres fuera de `._+/=-`: rechazados; la guía indica `--generate`.

## Despliegue (fuera del pipeline, solo con solicitud expresa del usuario)

- Cambian archivos de `host/` → nuevo hash del bundle: `aws_s3_object.host_bundle` con clave nueva
  (`create_before_destroy`, el objeto viejo se elimina) y actualización in-place de `aws_ssm_parameter.bundle_key`.
  Revisar el plan completo; el reemplazo del objeto requiere la confirmación humana de CLAUDE.md. En el host:
  `make provision` o el siguiente arranque. Usar `AWS_PROFILE=<perfil>` autorizado.
- Sin cambios en Lambdas ni en otros recursos.

## Orden de commits (rama `fix/28-followups`; mensajes en inglés, sin push)

1. `docs: add plan for issue 28 follow-ups (#28)` — solo este plan (lo commitea el orquestador o el coder; el
   planner no commitea según `.claude/agents/planner.md`).
2. `test: share a fake aws for documented secret helpers and check real argv and paths (#28)` — Paso 1 + cambios de
   `tests/static/control-app.bats` sobre el helper (rutas reales, argv, noclobber) junto con el `>|`/`rm -f` del Paso 4
   en `docs/control-app.md` (deben ir juntos para que el test pase).
3. `docs: set every SSM secret through a private temporary file (#28)` — Pasos 2-3, resto del Paso 4 (P2, comentarios),
   Paso 5, `tests/static/secret-docs.bats`, test de Requisitos.
4. `fix: forward the outer pipeline timeout signal to the running step (#28)` — Pasos 6-7 y test de pipeline.
5. `fix: reject leading-zero numbers and holds from a previous boot in the idle watcher (#28)` — Pasos 8-10 y tests de
   idle-check/remote.
6. `fix: anchor the Ubuntu origin in the Git installer and cover debpin upstream checks (#28)` — Paso 11 y tests.
7. `docs: update test coverage notes (#28)` — `tests/README.md` (puede ir dentro de los anteriores).

Cada commit con `make check` verde. Sin co-autoría prohibida: el repo es `gsulloa/...` (no `in-ventures`); usar el
trailer que indique el orquestador.

PLAN: READY
