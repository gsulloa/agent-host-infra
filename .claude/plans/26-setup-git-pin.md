# Issue #26: git pendiente por parches de Ubuntu y líneas `"$@" 0<&0` en `make setup`

## Handoff y estado

- Issue: https://github.com/gsulloa/agent-host-infra/issues/26 — "make setup: git queda pendiente por parches de Ubuntu y aparecen líneas sueltas en la salida". Leída con `gh issue view 26 --repo gsulloa/agent-host-infra`.
- Plan: `.claude/plans/26-setup-git-pin.md`.
- Rama: `fix/26-setup-git-pin` (worktree `/Users/gabrielulloa/.paseo/worktrees/198rmpdt/agent-host-26`).
- Base: `main` en `5748602`.
- PR: pendiente.
- Rol: planner. Etapa G1, ronda 0. Modelo: Claude `opus`. Coder previsto: Claude `sonnet`; reviewer: Claude `opus` (MODELS.md).
- Resultados previos: salida real de `make setup` en prod (2026-12-22):
  ```
  git requiere instalación/reparación explícita de versión 1:2.43.0-1ubuntu7.4 (sistema). [e/s/q]: e
  "$@" 0<&0
  Newer Git installed; keep it or update the controlled pin, no downgrade
  git pendiente; reanude setup para reintentar.
  ...
  openspec: versión fijada disponible.
  "$@" 0<&0
  ```
  y el resumen mostró `git: git version 2.43.0 (/usr/bin/git)` (revisión Ubuntu más nueva instalada por `unattended-upgrades`).
- Pipeline paralelo #27 modifica `host/core/bin/agent-host-idle-check` y quizá el fin del lease de setup en `host/core/bin/agent-host-setup`. Este plan **no toca** `agent-host-idle-check` y limita el cambio en `agent-host-setup` a la condición de "versión fijada" dentro de `prepare_tool` (líneas 148-150 actuales).
- Este plan no autoriza desplegar, ejecutar Terraform ni operar AWS.

## Diagnóstico (con evidencia)

### 1. Origen exacto de `"$@" 0<&0`

No proviene de `_pipeline_run` (`host/core/lib/pipeline.sh`). Proviene de `setup_foreground` en `host/core/lib/setup.sh` (líneas 282-293):

```bash
setup_foreground() {
	local result=0
	set -m
	"$@" <&0 &
	child=$!
	fg || result=$?
	...
}
```

El builtin `fg` de bash **imprime en stdout el texto del comando del job** antes de traerlo al primer plano. El texto del job es literalmente `"$@" 0<&0` (bash normaliza `<&0` a `0<&0`). El supervisor `agent-host-setup` llama `setup_foreground` dos veces en la ejecución reportada: una para el instalador de git (línea 163, tras elegir `e`) y otra para la sesión personal (línea 188, tras `openspec: versión fijada disponible.`). Coincide exactamente con las dos apariciones y su posición.

Reproducción local (macOS, bash 5.2 Homebrew, PTY del fixture `tests/fixtures/setup/pty.py`):

```
$ SETUP_INPUT='' python3 tests/fixtures/setup/pty.py bash -c 'source host/core/lib/setup.sh; setup_foreground true; echo rc=$?'
"$@" 0<&0
rc=0
```

Con `fg >/dev/null` la línea desaparece, la salida del hijo se conserva (el hijo ya tiene sus fds; la redirección solo afecta al builtin), el código de salida se propaga (`rc=7` probado), y el test de timeout del grupo de procesos sigue dando 124.

Efecto secundario adicional: `set -m` queda activo en el supervisor después de `setup_foreground`; cualquier job en segundo plano posterior en esa shell imprimiría notificaciones `[1]+ Done ...` (reproducido: `set -m; sleep 0.2 & wait` imprime `[1]+  Done  sleep 0.2`). Hoy no hay jobs posteriores en el supervisor, pero se restaura el estado previo de monitor para cumplir "ni otras notificaciones de jobs".

`_pipeline_run` no emite notificaciones: corre dentro de `agent-host-setup-user` / `agent-host-pipeline`, shells no interactivas `--noprofile --norc` sin `set -m`, donde bash no notifica jobs. **No se modifica `_pipeline_run`**, así se conserva intacto el manejo de señales/timeouts de #24.

### 2. Pin de git

- Definición: `host/versions.env:31` `GIT_PACKAGE_VERSION=1:2.43.0-1ubuntu7.4` (copiado a `/etc/agent-host/versions.env`).
- Supervisor (`host/core/bin/agent-host-setup`, `prepare_tool`): obtiene `dpkg-query -W -f='${Version}' git` y compara por igualdad exacta con el pin (`[[ "$current" == "$wanted" ]]`). Cualquier revisión distinta pide acción.
- Instalador (`host/agents/git/install.sh`): `return 0` solo si es exactamente igual; si `dpkg --compare-versions installed gt pin` rechaza con `Newer Git installed; ...` (rc 1 → "git pendiente"); si no, `apt-get update`, verifica con `apt-cache madison` que el pin exacto venga solo de `archive|security|ports.ubuntu.com` para git y git-man, e instala `git=<pin> git-man=<pin>`.
- Problema adicional latente: cuando Ubuntu publica `7.5`, el índice `noble-updates`/`noble-security` deja de ofrecer `7.4`; un host con git ausente o más viejo no podría instalar el pin exacto (fallaría con "unavailable").
- `host/core/provision` **no instala git** (git no está en `agent_clis`). `install_base_packages` instala paquetes apt sin versión. `install_node` usa `sort -V` con criterio "instalado >= requerido" sobre NodeSource (no es pin dpkg). **No hay otros pins de paquetes del sistema gestionados por apt**; el criterio nuevo aplica solo a git. Se deja constancia en la PR.

## Regla de versión (decisión)

Sea una versión Debian `[epoch:]upstream[-revision]`. Un `installed` **satisface** el pin `wanted` si y solo si:

1. Ambas cadenas son válidas: `^[0-9][A-Za-z0-9.+~:-]*$` (empiezan con dígito; nunca se interpretan como opciones).
2. `epoch` (0 si falta) y `upstream` (todo lo que queda tras quitar el epoch y el último `-revision`) son **idénticos**.
3. `installed == wanted`, o `dpkg --compare-versions "$installed" ge "$wanted"`.

Consecuencias con pin `1:2.43.0-1ubuntu7.4`:

| Instalado | Resultado |
| --- | --- |
| `1:2.43.0-1ubuntu7.4` | ok (exacto) |
| `1:2.43.0-1ubuntu7.5`, `...7.10`, `...7.4.1`, `...1ubuntu8` | ok (misma upstream, revisión más nueva) |
| `1:2.43.0-1ubuntu7.3`, `1:2.43.0-1ubuntu7` | requiere acción (más vieja) |
| `1:2.43.1-...`, `1:2.45.0-1` | requiere acción (otra upstream; nunca downgrade) |
| `1:2.42.0-1ubuntu9` | requiere acción (upstream más vieja) |
| `2.43.0-1ubuntu7.5` (epoch distinto) | requiere acción |
| vacío, `--x`, con `;` u otros caracteres | requiere acción |

No se usa el origen (`noble-updates`/`noble-security`) como criterio para el paquete **ya instalado**: dpkg no registra el origen y `apt-cache policy` deja de listar una revisión instalada en cuanto el archivo publica otra más nueva, lo que volvería a romper el caso. El origen Ubuntu se sigue exigiendo para lo que **instala** el instalador. Riesgo aceptado: un git de la misma upstream con revisión mayor proveniente de otro repositorio solo puede llegar con root; setup lo marcaría ok. Se documenta.

Instalación (git ausente o revisión vieja de la misma upstream): el instalador elige la **versión más alta** que satisfaga la regla y que `apt-cache madison` ofrezca para `git` **y** `git-man`, en todas sus líneas solo desde orígenes Ubuntu (misma regex actual). Si el pin exacto es el único ofrecido, instala el pin exacto (comportamiento actual). Instala siempre `git=<v> git-man=<v>`. Nunca hace downgrade.

## Alcance

1. Nueva librería `host/core/lib/debpin.sh` con la regla (funciones puras + `dpkg --compare-versions`).
2. `host/agents/git/install.sh`: aceptar revisiones más nuevas de la misma upstream sin tocar apt; rechazar otra upstream; instalar la mejor revisión Ubuntu >= pin de la misma upstream.
3. `host/core/lib/setup.sh`: helper `setup_tool_pinned` y `setup_foreground` silencioso con restauración de `set -m`.
4. `host/core/bin/agent-host-setup`: solo la condición de `prepare_tool` (usar `setup_tool_pinned` + mensaje de revisión aceptada).
5. Tests bats y documentación.

## Exclusiones

- No se toca `host/core/bin/agent-host-idle-check`, el lease de setup (`setup_lease_*`, `cleanup`, `remaining`) ni otras partes de `agent-host-setup` fuera de `prepare_tool` líneas 148-150 (coordina con #27).
- No se modifica `_pipeline_run`, `_pipeline_abort` ni `pipeline.sh`.
- No se cambia el valor de `GIT_PACKAGE_VERSION` (pasa a ser un piso dentro de la upstream 2.43.0; no hace falta subirlo).
- No se agrega git a `agent_clis` ni a `provision`; no se cambian Terraform, IAM, SG, SSM ni `unattended-upgrades`.
- No se cambia el criterio de pins npm/tarball (gh, codex, claude, openspec: igualdad exacta) ni de Node (`sort -V`).
- No se valida el origen del git ya instalado (ver regla).
- No se resuelve el caso `dpkg-query` en estado `rc` (config residual): comportamiento existente.

## Archivos

| Archivo | Cambio |
| --- | --- |
| `host/core/lib/debpin.sh` (nuevo) | `debpin_upstream`, `debpin_satisfied` |
| `host/core/lib/setup.sh` | `source` de `debpin.sh`; nuevo `setup_tool_pinned`; `setup_foreground` con `fg >/dev/null` y restauración de monitor |
| `host/core/bin/agent-host-setup` | `prepare_tool`: líneas 148-150 únicamente |
| `host/agents/git/install.sh` | `source` de `debpin.sh`; nueva lógica de aceptación/selección |
| `host/versions.env` | Comentario del pin: "piso dentro de la misma upstream" |
| `host/agents/README.md`, `docs/operations.md` (~línea 426) | Documentar la regla y el rechazo de otra upstream |
| `tests/core/setup.bats` | Ajustar test del instalador de git; tests nuevos (ver Pruebas) |
| `tests/core/debpin.bats` (nuevo) | Tests de la regla |

## Pasos de implementación

### Paso 1 — `host/core/lib/debpin.sh` (nuevo)

Shebang `#!/usr/bin/env bash` y comentario "no actions at source time" (como `setup.sh`). Contenido (probado como prototipo en planificación):

```bash
#!/usr/bin/env bash
# Debian package pin rule: no actions at source time. Arguments are data.
# A pin [epoch:]upstream[-revision] is satisfied by the same epoch and upstream
# with an equal or newer packaging revision (Ubuntu security/updates patches).
# Another upstream, older revision or malformed value needs explicit action.
debpin_upstream() {
	local value=$1 epoch=0
	[[ "$value" =~ ^[0-9][A-Za-z0-9.+~:-]*$ ]] || return 1
	if [[ "$value" =~ ^([0-9]+):(.+)$ ]]; then
		epoch=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
	fi
	if [[ "$value" == *-* ]]; then value=${value%-*}; fi
	[[ "$value" =~ ^[0-9][A-Za-z0-9.+~:-]*$ ]] || return 1
	printf '%s:%s\n' "$((10#$epoch))" "$value"
}

debpin_satisfied() {
	local installed=$1 wanted=$2 have want
	have=$(debpin_upstream "$installed") || return 1
	want=$(debpin_upstream "$wanted") || return 1
	[[ "$have" == "$want" ]] || return 1
	[[ "$installed" != "$wanted" ]] || return 0
	dpkg --compare-versions "$installed" ge "$wanted"
}
```

Notas: `epoch` con `10#` evita octal; si el epoch tiene más de ~18 dígitos la aritmética desborda — aceptable, el regex del pin lo controla el repo; opcionalmente limitar epoch a `{1,4}` dígitos en el regex (`^([0-9]{1,4}):(.+)$`, y si hay `:` sin cumplirlo → `return 1`). El coder debe aplicar esa limitación: si `value` contiene `:` y no coincide `^([0-9]{1,4}):(.+)$`, `return 1`.

### Paso 2 — `host/core/lib/setup.sh`

1. Al inicio (tras el comentario de cabecera), cargar la regla de forma relativa al archivo:
   ```bash
   # shellcheck disable=SC1091
   # shellcheck source=debpin.sh
   source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/debpin.sh"
   ```
   Verificar que `pipeline.sh` (que hace `source setup.sh`) y `agent-host-setup-user` sigan funcionando (los tests existentes lo cubren). Usar una variable local de nombre único si se prefiere (`_setup_lib_dir`), sin colisionar con `_pipeline_lib_dir`.
2. Nuevo helper (cerca de `setup_timed_choice`):
   ```bash
   # Root tool pin check: exact match, or for apt-managed git the same upstream
   # with an equal or newer Ubuntu revision. Never suggests a downgrade.
   setup_tool_pinned() {
   	local name=$1 current=$2 wanted=$3
   	[[ -n "$current" ]] || return 1
   	[[ "$current" != "$wanted" ]] || return 0
   	[[ "$name" == git ]] && debpin_satisfied "$current" "$wanted"
   }
   ```
3. `setup_foreground`:
   ```bash
   setup_foreground() {
   	local result=0 monitor=0
   	[[ $- != *m* ]] || monitor=1
   	set -m
   	"$@" <&0 &
   	child=$!
   	# fg prints the job's command text ("$@" 0<&0) on stdout; the job keeps
   	# its own descriptors, so only that echo is discarded.
   	fg >/dev/null || result=$?
   	# shellcheck disable=SC2034
   	child=''
   	# Restore job control so later background jobs print no notifications.
   	((monitor)) || set +m
   	return "$result"
   }
   ```
   Mantener el comentario existente sobre el grupo de procesos en primer plano. No cambiar `"$@" <&0 &`, `child=$!` ni el uso de `child` por el trap del supervisor (`kill -- -$child` sigue funcionando porque el job sigue siendo líder de su grupo con `set -m`).

### Paso 3 — `host/core/bin/agent-host-setup` (cambio mínimo)

Reemplazar solo:
```bash
	if [[ "$current" == "$wanted" ]]; then
		printf '%s: versión fijada disponible.\n' "$name"; return
	fi
```
por:
```bash
	if setup_tool_pinned "$name" "$current" "$wanted"; then
		if [[ "$current" == "$wanted" ]]; then
			printf '%s: versión fijada disponible.\n' "$name"
		else
			printf '%s: revisión %s aceptada para el pin %s (misma versión upstream; sin downgrade).\n' "$name" "$current" "$wanted"
		fi
		return
	fi
```
Nada más en ese archivo. `setup.sh` ya se carga en la línea 10, por lo que `debpin.sh` queda disponible sin nuevas líneas `source`.

### Paso 4 — `host/agents/git/install.sh`

1. Tras `set -euo pipefail`, cargar la regla desde el bundle (en host: `/opt/agent-host/agents/git/` → `/opt/agent-host/core/lib/`; en repo: `host/agents/git/` → `host/core/lib/`; el bundle es todo `host/` según `modules/host/bundle.tf`):
   ```bash
   # shellcheck disable=SC1091
   # shellcheck source=../../core/lib/debpin.sh
   source "$(cd "$(dirname "${BASH_SOURCE[0]}")/../../core/lib" && pwd)/debpin.sh"
   ```
   Si falta, `set -e` aborta (fail closed → "git pendiente").
2. Sustituir `git_pin_from_ubuntu` por un selector de candidato:
   ```bash
   # Versions offered for a package with an Ubuntu-only flag per line.
   git_offers() {
   	apt-cache madison "$1" | awk -F'|' '
    {gsub(/^[ \t]+|[ \t]+$/, "", $2)
     ok = ($3 ~ /https?:\/\/([a-z0-9.-]+\.)?(archive|security|ports)\.ubuntu\.com\/(ubuntu|ubuntu-ports)([ \t]|\/)/)
     print $2 "\t" ok}'
   }
   # Highest version satisfying the pin rule that both git and git-man offer
   # only from the Ubuntu archive. A version with any foreign line is refused.
   git_pin_candidate() {
   	local git_offers_list man_offers_list version best='' ok
   	git_offers_list=$(git_offers git) || return 1
   	man_offers_list=$(git_offers git-man) || return 1
   	while IFS=$'\t' read -r version ok; do
   		[[ -n "$version" ]] || continue
   		debpin_satisfied "$version" "$GIT_PACKAGE_VERSION" || continue
   		# Every line for this version, in both packages, must be Ubuntu.
   		awk -F'\t' -v v="$version" '$1 == v && $2 != 1 {bad=1} END {exit bad}' <<<"$git_offers_list" || continue
   		awk -F'\t' -v v="$version" '$1 == v {found=1; if ($2 != 1) bad=1} END {exit (!found || bad)}' <<<"$man_offers_list" || continue
   		if [[ -z "$best" ]] || dpkg --compare-versions "$version" gt "$best"; then best=$version; fi
   	done <<<"$git_offers_list"
   	[[ -n "$best" ]] || return 1
   	printf '%s\n' "$best"
   }
   ```
3. `git_install_package`:
   ```bash
   git_install_package() {
   	local installed target
   	case "$(dpkg --print-architecture)" in amd64 | arm64) ;; *) return 1 ;; esac
   	[[ "$GIT_PACKAGE_VERSION" =~ ^[0-9a-zA-Z.:+~-]+$ ]] || return 1
   	debpin_upstream "$GIT_PACKAGE_VERSION" >/dev/null || return 1
   	installed=$(dpkg-query -W -f='${Version}' git 2>/dev/null || true)
   	if [[ -n "$installed" ]] && debpin_satisfied "$installed" "$GIT_PACKAGE_VERSION"; then
   		[[ "$installed" == "$GIT_PACKAGE_VERSION" ]] ||
   			echo "Git $installed satisfies pin $GIT_PACKAGE_VERSION (same upstream, newer Ubuntu revision)" >&2
   		return 0
   	fi
   	if [[ -n "$installed" ]] && dpkg --compare-versions "$installed" gt "$GIT_PACKAGE_VERSION"; then
   		echo 'Installed Git is a different upstream than the controlled pin; update the pin, no downgrade' >&2
   		return 1
   	fi
   	apt-get update || return 1
   	target=$(git_pin_candidate) || {
   		echo 'Controlled Git pin from Ubuntu unavailable or conflicting origin' >&2
   		return 1
   	}
   	DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
   		"git=${target}" "git-man=${target}"
   }
   ```
   `git_install_main` sin cambios. Mantener `dpkg --print-architecture` y el chequeo Ubuntu 24.04.
   Nota: con `installed` de otra upstream **más vieja** (p. ej. 2.42.0) se sigue intentando instalar la mejor revisión de la upstream del pin (es una actualización, no downgrade), igual que el comportamiento actual con versiones viejas.

### Paso 5 — Documentación

- `host/versions.env`: comentario sobre `GIT_PACKAGE_VERSION`: "Floor within upstream 2.43.0: newer Ubuntu revisions (unattended-upgrades) satisfy it; another upstream needs a reviewed pin change."
- `host/agents/README.md` (párrafo "Interactive setup"): describir la regla (misma epoch+upstream, revisión >= ; instala la revisión Ubuntu más alta disponible; rechaza otra upstream y nunca hace downgrade).
- `docs/operations.md` (~426-429): mismo contenido en una o dos frases, y que setup muestra "revisión X aceptada".

### Paso 6 — `make fmt` y `make check`

Ejecutar `make fmt` (shfmt) y `make check`. Ver nota de entorno abajo.

## Pruebas (bats)

### `tests/core/debpin.bats` (nuevo)

- `setup()`: `source host/core/lib/debpin.sh`; crear `$TEST_TMP/bin/dpkg` fake que implemente `--compare-versions a ge|gt b` con `sort -V` (suficiente para los datos de prueba; GNU/BSD `sort -V` ordenan correctamente `7.3 < 7.4 < 7.4.1 < 7.5 < 7.10` y `1ubuntu7 < 1ubuntu7.4`, verificado), anteponer a PATH.
- Test "acepta misma upstream con revisión igual o más nueva": `1:2.43.0-1ubuntu7.4`, `...7.5`, `...7.10`, `...7.4.1`, `1:2.43.0-1ubuntu8` → status 0.
- Test "rechaza revisión más vieja, otra upstream, otro epoch y valores malformados": `...7.3`, `1:2.43.0-1ubuntu7`, `1:2.43.1-1ubuntu1`, `1:2.45.0-1`, `1:2.42.0-1ubuntu9`, `2.43.0-1ubuntu7.5`, `''`, `--x`, `'1:2.43.0-1ubuntu7.5;x'`, `$'1:2.43.0-1ubuntu7.5\n'` → status 1.
- Test "usa dpkg real cuando existe": `command -v /usr/bin/dpkg || skip`; mismos casos clave (7.5 ok, 7.3 no, 2.45.0 no) sin el fake (usar PATH sin `$TEST_TMP/bin`).
- Test de que `debpin_satisfied` no llama dpkg cuando la upstream difiere (fake dpkg registra llamadas en un archivo; para `1:2.45.0-1` el archivo queda vacío).

### `tests/core/setup.bats`

1. Reescribir el test "Git installer uses exact Ubuntu pins idempotently and refuses downgrade or foreign origin" (o dividirlo en dos) con fakes nuevos:
   - `dpkg` fake: `--print-architecture` → `${SETUP_GIT_ARCH:-arm64}`; `--compare-versions` con `sort -V` (reemplaza `SETUP_GIT_NEWER`).
   - `apt-cache` fake: imprime una línea por versión de `${SETUP_GIT_OFFERED:-$GIT_PACKAGE_VERSION}` (lista separada por espacios) con origen `${SETUP_GIT_ORIGIN:-ports.ubuntu.com}`; si `SETUP_GIT_FOREIGN_VERSION` está definido, agrega una línea extra de esa versión con origen `evil.test`; si `SETUP_GITMAN_MISSING=1` y `$2 == git-man`, no imprime nada.
   - Casos (contando llamadas en `$SETUP_APT_CALLS`):
     a. Ausente, ofrecido solo el pin → instala `git=1:2.43.0-1ubuntu7.4 git-man=1:2.43.0-1ubuntu7.4` (línea exacta actual).
     b. Instalado == pin → rc 0, sin llamadas nuevas a apt-get.
     c. **Instalado `1:2.43.0-1ubuntu7.5`** → rc 0, **sin llamadas a apt-get** (ni `update`), stderr contiene `satisfies pin`.
     d. **Instalado `1:2.45.0-1`** (otra upstream más nueva) → rc 1, sin llamadas a apt-get, mensaje `different upstream`.
     e. Instalado `1:2.43.0-1ubuntu7.3`, ofrecidos `1:2.43.0-1ubuntu7 1:2.43.0-1ubuntu7.5` → instala `git=1:2.43.0-1ubuntu7.5 git-man=1:2.43.0-1ubuntu7.5` (nunca `1ubuntu7`).
     f. Ausente, ofrecidos solo `1:2.43.0-1ubuntu7 1:2.45.0-1` → rc 1, sin línea `install`.
     g. `SETUP_GIT_ORIGIN=evil.test` → rc 1, sin nueva línea `install` (caso actual).
     h. Ofrecido `...7.5` desde Ubuntu y además `SETUP_GIT_FOREIGN_VERSION=1:2.43.0-1ubuntu7.5` → rc 1 si es el único candidato (o elige `7.4` si también se ofrece limpio; cubrir el caso "único").
     i. `SETUP_GITMAN_MISSING=1` → rc 1, sin `install`.
     j. Arquitectura `riscv64` → rc 1 (caso actual).
2. Nuevo test "setup_tool_pinned acepta revisión Ubuntu más nueva solo para git": con dpkg fake; `git 1:2.43.0-1ubuntu7.5 1:2.43.0-1ubuntu7.4` → 0; `git 1:2.43.0-1ubuntu7.3 ...` → 1; `git 1:2.45.0-1 ...` → 1; `git '' ...` → 1; `gh 2.106.0 2.105.0` → 1; `gh 2.105.0 2.105.0` → 0.
3. Nuevo test "setup_foreground no imprime el texto del job ni notificaciones y conserva salida y código":
   ```bash
   run python3 "$PTY" bash -c 'source "$SETUP_LIB"; setup_foreground bash -c "[[ -t 0 && -t 1 ]] && echo child-tty; exit 7"; rc=$?; echo "rc=$rc flags=$-"; sleep 0.1 & wait; echo end'
   ```
   Aserciones: `status` 0; output contiene `child-tty`, `rc=7`, `end`; output **no** contiene `0<&0`, `"$@"`, `Done`, `[1]`; la parte `flags=` no contiene `m`.
4. El test existente "foreground process group keeps controlling TTY and timeout bounds CLI grandchildren" se mantiene sin cambios y debe seguir dando 124 sin el archivo `escaped-child` (cobertura de señales/timeouts). Agregar a ese test `[[ "$output" != *'0<&0'* ]]`.
5. Test estático (en `tests/static/repo-invariants.bats` o `setup.bats`): `grep -q 'setup_tool_pinned "\$name" "\$current" "\$wanted"' host/core/bin/agent-host-setup` y `grep -q 'fg >/dev/null' host/core/lib/setup.sh`; y que `pipeline.sh` sigue con `timeout -k 5s "${secs}s" "$@"` y `trap _pipeline_abort INT TERM HUP` (guarda de no regresión de #24).
6. Los tests existentes de `tests/core/pipeline.bats` deben pasar sin cambios (prueba de que `_pipeline_run` no se tocó).

### Nota de entorno local (para coder y reviewer)

En esta estación, `python3` resuelve primero a un shim de asdf (`~/.asdf/shims/python3`) que falla con rc 126 cuando los tests cambian `HOME`; eso hace fallar 14 tests PTY de `tests/core/setup.bats` **ya en `main`** (no es regresión). Con `PATH=/opt/homebrew/bin:$PATH` pasan 26/26 de `setup.bats` y 18/18 de `pipeline.bats` en la base. Ejecutar los gates así:

```bash
PATH=/opt/homebrew/bin:$PATH make check
PATH=/opt/homebrew/bin:$PATH make check-strict
```

Registrar en la PR que se usó ese PATH. No modificar los tests ni el fixture para esquivarlo.

## Criterios de aceptación

- [ ] Con git instalado en `1:2.43.0-1ubuntu7.5` (misma upstream, revisión más nueva) y pin `1:2.43.0-1ubuntu7.4`, `prepare_tool git` imprime `git: revisión ... aceptada ...` sin preguntar `[e/s/q]`, sin marcar pendiente, y el instalador devuelve 0 sin llamar a apt.
- [ ] Revisión más vieja de la misma upstream, otra upstream (más nueva o más vieja), otro epoch o valor malformado siguen requiriendo acción explícita; el instalador nunca hace downgrade y rechaza otra upstream más nueva.
- [ ] Al instalar, se elige la revisión Ubuntu más alta >= pin de la misma upstream, para git y git-man, rechazando versiones con cualquier origen no Ubuntu.
- [ ] `make setup` no imprime `"$@" 0<&0` ni notificaciones de jobs; `setup_foreground` conserva TTY del hijo, propaga el código y el timeout sigue matando nietos (test existente con 124).
- [ ] `_pipeline_run` y el resto de `pipeline.sh` sin cambios.
- [ ] Cambios en `agent-host-setup` limitados a la condición de `prepare_tool`; `agent-host-idle-check` intacto.
- [ ] Tests bats nuevos/ajustados para ambos problemas.
- [ ] `make check-strict` verde (con el PATH indicado en esta estación).

## IAM / SG / secretos

- IAM: sin cambios. SG: sin cambios, sin ingress. Secretos: ninguno nuevo; no se leen ni imprimen secretos. Los mensajes nuevos imprimen solo versiones de paquetes.
- Blast radius: el instalador corre como root (igual que hoy) y solo invoca `apt-get update/install` con versiones validadas por regex y origen Ubuntu; ahora además **evita** llamadas a apt cuando la revisión instalada ya satisface la regla (menos superficie). La aceptación de revisiones más nuevas confía en la base dpkg, escribible solo por root.
- `setup_foreground` mantiene el mismo modelo de grupo de procesos y el trap del supervisor; solo se descarta el eco de `fg` en stdout (stderr intacto).

## Costos y apagado

- Sin recursos AWS nuevos ni cambios de Terraform; costo incremental cero. Un bundle nuevo (objeto S3 de unos KB) se publica solo cuando el usuario despliegue explícitamente.
- Apagado: no cambia el lease de setup (máximo 60 min), el watcher de inactividad ni max uptime. Efecto positivo: setup deja de terminar en `Completado con pendientes` (exit 2) por git, sin alargar la sesión.

## Riesgos y coordinación

- Conflicto con #27 en `agent-host-setup`: limitado a 3 líneas de `prepare_tool`; si #27 mergea antes, rebasear con merge normal (sin force-push) y re-ejecutar el gate.
- `sort -V` en fakes no replica exactamente `dpkg` (p. ej. `~`); los datos de prueba lo evitan y hay un test con dpkg real cuando existe.
- Despliegue: requiere publicar bundle y `make provision` por solicitud explícita del usuario; no forma parte de este pipeline.
