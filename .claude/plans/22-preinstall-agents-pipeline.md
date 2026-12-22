# Issue #22: preinstalar agents-pipeline y openspec en el host (sin SSH)

## Handoff y estado

- Issue: https://github.com/gsulloa/agent-host-infra/issues/22 — "Preinstalar el agents-pipeline y openspec en el host (y evitar el clone por SSH)". Leída con `gh issue view 22 --repo gsulloa/agent-host-infra`.
- Plan: `.claude/plans/22-preinstall-agents-pipeline.md`.
- Rama: `feat/22-preinstall-agents-pipeline` (worktree `/Users/gabrielulloa/.paseo/worktrees/198rmpdt/agent-host-22`).
- Base: `main` en `97bd34b`.
- PR: pendiente.
- Rol: planner. Etapa G1, ronda 0. Modelo: Claude `opus`. Coder previsto: Claude `sonnet`; reviewer: Claude `opus` (MODELS.md).
- Resultados previos: ninguno. Prod desplegado; el host tiene Node 22.16 de NodeSource (npm global con prefijo `/usr`, root), `gh` autenticado por el usuario `agent` mediante `make setup` (#8), runtime Paseo como `agent` con `ProtectSystem=full` y `ReadWritePaths=/home/agent /run/agent-host`.
- Este plan no autoriza desplegar, ejecutar Terraform mutante ni operar AWS.

## Alcance

1. **openspec** como CLI global root-owned, versión fijada `1.6.0`, instalada por el provisioner como un agent CLI más (`host/agents/openspec/install.sh`, pin `OPENSPEC_VERSION` en `host/versions.env`, nombre `openspec` en `agent_clis`). Reparable desde el supervisor de `make setup`.
2. **agents-pipeline** en `/home/agent/.meki-pipeline` (dueño `agent`, volumen persistente cifrado), instalado y refrescado por un script nuevo que:
   - clona con `gh repo clone` por HTTPS cuando falta el repo, nunca SSH;
   - refresca con `git pull --ff-only` + `bash ~/.meki-pipeline/repo/bin/bootstrap.sh` cuando ya existe;
   - verifica `node ~/.meki-pipeline/current/bin/agents-pipeline.mjs brief pipeline` (rc 0);
   - corre siempre como `agent`, nunca como root, con entorno limpio y timeouts;
   - se omite sin error cuando `gh` no está instalado/autenticado, el home persistente no está montado o está deshabilitado.
3. Dos puntos de invocación del pipeline:
   - **provision** (root, desatendido): paso no fatal después de `install_agent_clis`. Cubre `make provision` y el primer arranque de una instancia recreada sobre un volumen con `gh` ya autenticado.
   - **`make setup`** (interactivo, como `agent`): paso nuevo del asistente después del login de GitHub/Codex/Claude. Cubre el volumen nuevo, donde `gh` recién se autentica en ese mismo asistente.
4. Tests bats con fakes, documentación (`docs/operations.md`, `host/agents/README.md`) y defaults de `agent_clis`.

## Exclusiones

- No se agregan claves SSH, `known_hosts`, ingress/egress, NAT/EIP, IAM ni recursos nuevos.
- No se usa el secreto SSM `gh_token`/`GH_TOKEN` para clonar: la credencial es la sesión personal de `gh` del usuario `agent`. El supervisor de setup ya trata `GH_TOKEN` en el entorno del servicio como conflicto, y mezclar ambas identidades ampliaría el blast radius.
- No se modifica `~/.gitconfig` ni la configuración global Git de `agent` (sin `url.*.insteadOf` global). La reescritura a HTTPS se aplica solo en el entorno de nuestras invocaciones (ver "Prevención de SSH").
- No se escribe `~/.meki-pipeline/config.json` ni se fija una versión del pipeline desde este repo; se respeta el `pin_version` nativo del pipeline si el usuario lo define.
- No se cambia la unidad del runtime (`runtime.service`): `/usr/bin/openspec` ya está en el PATH por defecto de systemd y `~/.meki-pipeline`/`~/.claude` ya están bajo `ReadWritePaths=/home/agent`.
- No se desactiva la telemetría de openspec (`OPENSPEC_TELEMETRY=0`/`DO_NOT_TRACK=1`): requeriría tocar unidades del runtime o perfiles; queda como follow-up sugerido en la PR.
- No se ejecuta `/pipeline-sync` ni nada dentro de repos consumidores; no se instalan dependencias npm de proyectos.
- No se cambia cloud-init ni la frecuencia de provision (sigue siendo primer arranque y `make provision`). El pipeline mantiene además su propio update-check en SessionStart.

## Evidencia relevada (lectura)

- `host/core/provision` instala agent CLIs iterando `agent_clis` (SSM `/agent-host/config/agent_clis`, default Terraform `["claude-code","codex","gh"]` en `modules/host/variables.tf:80` y `envs/prod/variables.tf:83`; `envs/prod/terraform.tfvars` no lo sobreescribe). Cada `host/agents/<cli>/install.sh` lee el pin de `/etc/agent-host/versions.env`, es idempotente vía `npm ls -g --json` y corre como root.
- Provision solo corre en el primer arranque (cloud-init `runcmd`) y con `make provision` (`ssm_run 900`, `bin/agent-host:503`).
- `host/core/bin/agent-host-setup` (root) repara herramientas con `prepare_tool` y lanza `agent-host-setup-user` como `agent` con `env -i`, `PATH=/usr/local/bin:/usr/bin:/bin`, HOME `/home/agent`, dentro de un deadline de 60 min. Los pasos personales están en el heredoc `STEPS` de `setup_user_flow`. `host/core/lib/setup.sh` ya provee `setup_home_path` (rechaza symlinks) y `setup_repo` (allowlist OWNER/REPO).
- `MekiLabs/agents-pipeline` (privado, rama `master`, tags `v2.17.0`...) — `bin/bootstrap.sh` (leído con `gh api`, solo lectura):
  - preflight: node >= 20, git, `gh auth status`;
  - `REMOTE=${MEKI_PIPELINE_REMOTE:-git@github.com:MekiLabs/agents-pipeline.git}`; si falta `~/.meki-pipeline/repo` intenta `git clone "$REMOTE"` (SSH, se cuelga) y luego `gh repo clone`;
  - paso 3b: si `origin` contiene `gsulloa/agents-pipeline` hace `git remote set-url origin git@github.com:MekiLabs/agents-pipeline.git` (reescritura a SSH);
  - `git fetch --tags`, `node repo/bin/agents-pipeline.mjs self-update` (crea worktree `versions/<tag>` del último `v*` o de `pin_version` y apunta `current`), `link-skills` en `~/.claude/skills`, y solo advierte si falta openspec 1.6.x.
  - `lib/self-update.mjs`: `fetchTags` usa `MEKI_PIPELINE_REMOTE` si está definido, si no `origin`; git con timeout 60 s.
- `@fission-ai/openspec@1.6.0`: `engines.node >=20.19.0`, bin `openspec`, `postinstall` solo imprime un tip de completions (seguro omitir con `--ignore-scripts`), dependencias JS puras, telemetría PostHog con opt-out por env. `openspec --version` imprime la versión (commander `.version`).

## Diseño

### A. openspec (root, provision y setup)

- `host/versions.env`: agregar bajo "Agent CLIs":
  ```
  # Spec CLI required by the agents pipeline (skills openspec-*).
  OPENSPEC_VERSION=1.6.0
  ```
- `host/agents/openspec/install.sh` (nuevo, ejecutable, mismo patrón que `claude-code/install.sh`):
  - `set -euo pipefail`; leer `OPENSPEC_VERSION` del entorno o de `${AGENT_HOST_ETC}/versions.env`; fallar claro si falta.
  - Validar el pin con `^[0-9]+\.[0-9]+\.[0-9]+$`.
  - Idempotencia: `npm ls -g --depth=0 --json @fission-ai/openspec | jq -r '.dependencies["@fission-ai/openspec"].version // empty'`; si coincide, `echo "openspec X already installed"` y salir 0.
  - Instalar: `npm install -g --ignore-scripts "@fission-ai/openspec@${VERSION}"` (sin scripts de ciclo de vida ejecutados como root; el único `postinstall` es un tip). Exportar `OPENSPEC_NO_COMPLETIONS=1 CI=1` no es necesario con `--ignore-scripts`.
  - Verificación posterior: `openspec --version` debe imprimir exactamente `$VERSION`; si no, salir 1 con mensaje.
  - No escribir en `$HOME` de agent, no iniciar sesión, no imprimir tokens.
- `agent_clis` default → `["claude-code", "codex", "gh", "openspec"]` en `modules/host/variables.tf` y `envs/prod/variables.tf` (descripciones sin cambios).
- `host/core/bin/agent-host-setup`:
  - agregar `OPENSPEC_VERSION` a la lista `for key in ...` de pins requeridos;
  - en `prepare_tool`, caso `openspec) current=$(openspec --version 2>/dev/null | awk 'NR==1 {print $1}') ;;`;
  - `prepare_tool openspec /opt/agent-host/agents/openspec/install.sh "$OPENSPEC_VERSION"` después de `claude`.
- `agent-host-setup-user` `setup_summary`: agregar `openspec` a la lista de herramientas mostradas (`openspec --version`).

PATH: NodeSource usa prefijo global `/usr`, por lo que el binario queda en `/usr/bin/openspec` (root-owned, solo lectura bajo `ProtectSystem=full`, lo que es correcto). Está en el PATH por defecto de systemd, de las sesiones SSM/shell y del setup (`/usr/local/bin:/usr/bin:/bin`). Con nvm cargado con `--no-use` no hay sombra; si el usuario hace `nvm use`, `/usr/bin/openspec` sigue en PATH y su `#!/usr/bin/env node` usará el Node del proyecto (22.16, cumple `>=20.19`). No hardcodear `/usr/bin` en el instalador.

### B. agents-pipeline (siempre como `agent`)

Archivos nuevos:

1. `host/core/lib/pipeline.sh` — biblioteca sin efectos al ser sourced (igual que `setup.sh`). Puede hacer `source` de `setup.sh` para reutilizar `setup_home_path` y `setup_repo`. Funciones:

   - `pipeline_git_env` — exporta en el proceso actual (y por herencia a `gh`, `git`, `bash bootstrap.sh` y `node self-update`) un entorno Git acotado, sin tocar archivos de configuración:
     ```
     GIT_TERMINAL_PROMPT=0
     GIT_SSH_COMMAND=/bin/false          # cualquier intento SSH falla en el acto, no cuelga
     GIT_ALLOW_PROTOCOL=https            # git rechaza ssh/git/file/ext en transporte
     GH_PROMPT_DISABLED=1 GH_NO_UPDATE_NOTIFIER=1 GH_SPINNER_DISABLED=1 NO_COLOR=1
     GIT_CONFIG_COUNT=6
     GIT_CONFIG_KEY_0=url.https://github.com/.insteadOf      GIT_CONFIG_VALUE_0=git@github.com:
     GIT_CONFIG_KEY_1=url.https://github.com/.insteadOf      GIT_CONFIG_VALUE_1=ssh://git@github.com/
     GIT_CONFIG_KEY_2=credential.https://github.com.helper   GIT_CONFIG_VALUE_2=   (vacío: resetea helpers heredados)
     GIT_CONFIG_KEY_3=credential.https://github.com.helper   GIT_CONFIG_VALUE_3=!gh auth git-credential
     GIT_CONFIG_KEY_4=core.hooksPath                         GIT_CONFIG_VALUE_4=/dev/null
     GIT_CONFIG_KEY_5=core.fsmonitor                         GIT_CONFIG_VALUE_5=false
     ```
     Además `unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN GH_HOST` por defensa (en provision ya llegan limpios por `env -i`). Comentar en el código que `url.*.insteadOf` y los `GIT_CONFIG_*` solo viven en este proceso: el `~/.gitconfig` del usuario no se toca.
   - `pipeline_repo_url <owner/repo>` → `https://github.com/<owner>/<repo>.git`.
   - `pipeline_origin_ok <url> <owner/repo>` — acepta solo estas formas (sin userinfo, sin query): `https://github.com/O/R`, `https://github.com/O/R.git`, `git@github.com:O/R(.git)`, `ssh://git@github.com/O/R(.git)`, y el legado `gsulloa/agents-pipeline` en las mismas formas solo cuando `O/R` es `MekiLabs/agents-pipeline`. Cualquier otro origin (fork, mirror, otra cuenta) se considera ajeno.
   - `pipeline_prereqs` — devuelve 3 (omitido) con mensaje corto si: `AGENTS_PIPELINE_REPO` vacío (deshabilitado); `node`, `git` o `gh` ausentes; Node < 20; `timeout 30 gh auth status --hostname github.com >/dev/null 2>&1` falla (mensaje: "gh no autenticado; ejecute make setup"). Nunca imprimir la salida de `gh auth status`.
   - `pipeline_install <home>` — flujo principal, con `umask 077`:
     1. `setup_repo "$AGENTS_PIPELINE_REPO"` (rechaza valores inválidos → rc 1). Rutas: `base=$home/.meki-pipeline`, `repo=$base/repo`. `setup_home_path "$home" "$repo"` y `setup_home_path "$home" "$base/current"` (sin symlinks en `.meki-pipeline`/`repo`; `current` *es* un symlink gestionado por el pipeline, así que validar solo `$base` y `$repo` y que `current`, si existe, sea symlink relativo a `versions/<semver>`).
     2. Lock: `mkdir -p "$base"`; `exec {fd}>"$base/.agent-host-refresh.lock"`; `flock -n "$fd"` o rc 3 ("refresco en curso").
     3. Si `$repo` no existe: clonar a un temporal hermano y mover atómicamente:
        ```
        tmp=$(mktemp -d "$base/.repo-clone.XXXXXXXX")
        timeout -k 5s 300s gh repo clone "$AGENTS_PIPELINE_REPO" "$tmp/repo" -- --quiet
        mv -T "$tmp/repo" "$repo"; rmdir "$tmp"
        ```
        En fallo, `rm -rf -- "$tmp"` (solo el temporal propio) y rc 1. Así una clonación parcial nunca deja un `repo/` que haga que bootstrap omita el clone. `gh repo clone` usa HTTPS porque `gh auth login` se hizo con `--git-protocol https` y además el `insteadOf` acotado lo garantiza.
     4. Si `$repo` existe: debe ser directorio con `.git` (sin symlink); leer `origin`. Si no pasa `pipeline_origin_ok` → mensaje "origin ajeno conservado; revisión manual" y rc 1 (no se ejecuta su bootstrap). Si pasa y no es exactamente la URL HTTPS canónica → `git -C "$repo" remote set-url origin "$(pipeline_repo_url ...)"` (esto neutraliza por adelantado el paso 3b de bootstrap, que solo reescribe a SSH cuando origin contiene `gsulloa/agents-pipeline`).
        Refresco: si `git -C "$repo" status --porcelain --untracked-files=no` está vacío y hay rama actual (`symbolic-ref -q HEAD`), `timeout -k 5s 120s git -C "$repo" pull --ff-only --quiet`; si el árbol está sucio, en HEAD detached o el pull falla, registrar aviso ("pull omitido: cambios locales/no fast-forward") y continuar con bootstrap. Nunca `reset`, `stash`, `checkout` ni `clean`.
     5. Bootstrap: `MEKI_PIPELINE_HOME="$base" MEKI_PIPELINE_REMOTE="$(pipeline_repo_url ...)" timeout -k 5s 300s bash "$repo/bin/bootstrap.sh"`, con stdout/stderr pasados tal cual (no contienen secretos; muestran versión). `MEKI_PIPELINE_REMOTE` HTTPS evita que el `git clone` SSH de bootstrap o `fetchTags` usen otra URL aun si algo cambiara origin. Si `bootstrap.sh` no existe o no es archivo regular → rc 1.
     6. Post-check origin: si quedó distinto de la URL HTTPS canónica (p. ej. una versión futura de bootstrap la reescribe), volver a `remote set-url` a HTTPS y registrar aviso.
     7. Verificación: `timeout -k 5s 60s node "$base/current/bin/agents-pipeline.mjs" brief pipeline >/dev/null` con `cd "$home"`; rc distinto de 0 → rc 1 ("verificación brief pipeline falló"). Leer `$base/current/VERSION`, validar `^[0-9]+\.[0-9]+\.[0-9]+$` y emitir "agents-pipeline <versión> activo". Si `command -v openspec` existe, verificar `openspec --version` == `OPENSPEC_VERSION` y si no, aviso (no fallo: openspec lo instala root).
     Códigos de retorno: 0 instalado/refrescado y verificado; 3 omitido por prerequisito; 1 fallo.
   - `pipeline_status <home>` — para el resumen de setup: imprime versión activa o `pendiente`/`deshabilitado` sin red.

2. `host/core/bin/agent-host-pipeline` — entrypoint ejecutable (`#!/usr/bin/env bash`, `set +x`, `set -euo pipefail`, `umask 077`), dos modos:
   - `--provision` (root): requiere `id -u` = 0 (salvo `AGENT_HOST_DRY_RUN`, que solo loguea). Lee `/etc/agent-host/versions.env` (o `AGENT_HOST_ETC`), si `AGENTS_PIPELINE_REPO` vacío → rc 3. Verifica `getent passwd agent` con HOME `/home/agent`, uid != 0, `/home/agent` no symlink y `mountpoint -q /home/agent` (si no, rc 3 "home persistente no montado"; nunca escribir en el disco raíz). Luego re-ejecuta como agent con entorno limpio y tope total:
     ```
     timeout -k 10s "${AGENT_HOST_PIPELINE_TIMEOUT:-600}" runuser -u agent -- env -i \
       HOME=/home/agent USER=agent LOGNAME=agent SHELL=/bin/bash LANG=C.UTF-8 \
       PATH=/usr/local/bin:/usr/bin:/bin \
       /bin/bash --noprofile --norc "$script_dir/agent-host-pipeline" --user
     ```
     (`cd /home/agent` antes; sin `BASH_ENV`, credenciales AWS ni tokens). Propaga rc 0/1/3; 124/137 se reportan como 1 con "timeout".
   - `--user` (agent): rechaza uid 0 (nunca corre bootstrap como root), exige `HOME` == `getent` HOME del usuario actual, carga `versions.env`, `source lib/pipeline.sh`, `pipeline_git_env`, `pipeline_prereqs || exit $?`, `pipeline_install "$HOME"`.
   - Cualquier otro argumento: uso + rc 2.
   - Logs con `log info|warn` de `common.sh` (JSON a stderr), sin URLs con credenciales ni salida de `gh auth`.

3. `host/versions.env`: agregar
   ```
   # Agents pipeline cloned over HTTPS with the agent's gh session; empty disables it.
   # The active release follows the pipeline's own v* tags (or its pin_version).
   AGENTS_PIPELINE_REPO=MekiLabs/agents-pipeline
   ```

Cambios en archivos existentes:

4. `host/core/provision`: función nueva y llamada después de `install_agent_clis "$agent_clis"` y antes de `install_runtime`:
   ```bash
   refresh_agents_pipeline() {
   	local rc=0
   	if [[ "$dry_run" == 1 ]]; then
   		log info 'dry-run: would refresh the agents pipeline as the agent user'
   		return 0
   	fi
   	"${AGENT_HOST_RUNTIME_DIR}/core/bin/agent-host-pipeline" --provision || rc=$?
   	case "$rc" in
   	0) log info 'agents pipeline ready' ;;
   	3) log info 'agents pipeline pending: authenticate gh with make setup' ;;
   	*) log warn "agents pipeline refresh failed (rc ${rc}); provisioning continues" ;;
   	esac
   }
   ```
   Nunca debe abortar provision (`|| rc=$?` dentro de `set -e`).
5. `host/core/bin/agent-host-setup-user`:
   - `setup_pipeline()`: `[[ -n "${AGENTS_PIPELINE_REPO:-}" ]] || { printf 'Pipeline deshabilitado en el bundle.\n'; return 0; }`; invoca en subshell `( source "$script_dir/../lib/pipeline.sh"; pipeline_git_env; pipeline_prereqs && pipeline_install "$HOME" )`. rc 3 → mensaje "Requiere GitHub autenticado; complete el paso GitHub y reintente" y return 1; rc 1 → return 1 (pendiente, reintentable). El deadline global del supervisor sigue acotando todo.
   - Insertar en `STEPS` entre `Claude con suscripción:setup_claude` y `Clonar repositorios:setup_repos`: `Pipeline de agentes y openspec:setup_pipeline`.
   - `setup_summary`: línea `  agents-pipeline: <versión>|pendiente|deshabilitado` vía `pipeline_status`; marcar `pending=1` si habilitado y no activo.
6. `host/core/bin/agent-host-setup` (ver A) para openspec.

### Prevención de SSH (por qué así)

- Ruta primaria: `gh repo clone` antes de bootstrap, por lo que el `git clone "$REMOTE"` SSH de bootstrap nunca se ejecuta (solo corre si `repo/` falta).
- Defensa en profundidad acotada al proceso: `MEKI_PIPELINE_REMOTE` HTTPS, `insteadOf` para `git@github.com:` y `ssh://git@github.com/`, `GIT_ALLOW_PROTOCOL=https`, `GIT_SSH_COMMAND=/bin/false`. Con esto un intento SSH falla en milisegundos en vez de colgarse durante minutos.
- Paso 3b de bootstrap (`remote set-url ... git@github.com:`): solo se dispara con origin `gsulloa/agents-pipeline`; lo normalizamos a HTTPS MekiLabs antes y comprobamos después.
- Alternativa evaluada y descartada: `git config --global url.https://github.com/.insteadOf git@github.com:` para `agent`. Ventaja: las ejecuciones posteriores del pipeline (update-check en SessionStart) y otros repos también evitarían SSH. Desventajas: altera silenciosamente todos los repos del usuario, interfiere con la validación cuidadosa de `~/.gitconfig`/XDG del setup (#7/#8) y no es necesaria porque origin queda en HTTPS y el pipeline usa `origin` (o `MEKI_PIPELINE_REMOTE`). Si el usuario la quiere, puede agregarla manualmente; documentarlo en operations.md como opción no aplicada.
- Las ejecuciones posteriores del pipeline fuera de nuestro script (hooks de Claude) usan el `~/.gitconfig` del usuario, donde `make setup` ya configuró `gh auth setup-git` para github.com, y origin HTTPS. No dependen de SSH.

### Cadena de suministro (trade-off documentado)

- `bootstrap.sh` se ejecuta desde la punta de `master` de un repo privado y luego activa el último tag `v*` (o `pin_version`). Quien pueda escribir en `MekiLabs/agents-pipeline` puede ejecutar código como `agent` en el host durante provision/setup.
- Mitigaciones incluidas: nunca como root; entorno limpio sin tokens de proceso ni credenciales AWS; repo y owner fijos en el bundle con allowlist de origin; sin protocolos distintos de HTTPS; hooks de Git deshabilitados durante nuestras operaciones; pull solo fast-forward (un force-push upstream no se aplica en silencio); timeouts.
- Riesgo residual aceptado: el código del pipeline ya se ejecuta como `agent` en cada sesión de Claude (hooks SessionStart y `self-update` propio), con acceso a las mismas credenciales (`gh`, Claude, Codex) y worktrees. Preinstalarlo no amplía la frontera de confianza; solo adelanta el momento y lo hace desatendido en provision.
- Alternativas no adoptadas (la issue pide refresco): (a) fijar un tag en `versions.env` y ejecutar `self-update --to` — contradice el auto-update nativo del pipeline, que movería `current` igual en la siguiente sesión salvo `pin_version`; (b) verificar firmas de tags — el repo no publica tags firmados verificables desde aquí. El usuario puede congelar versión con `pin_version` en `~/.meki-pipeline/config.json`, que bootstrap/self-update respetan y este repo no toca. Deshabilitar por completo: `AGENTS_PIPELINE_REPO=` en `versions.env` + nuevo bundle.

## Archivos

Nuevos:
- `host/agents/openspec/install.sh` (0755)
- `host/core/lib/pipeline.sh`
- `host/core/bin/agent-host-pipeline` (0755)
- `tests/core/pipeline.bats`
- `tests/fixtures/pipeline/` (fakes: `gh`, `node`, `npm`, `openspec`, `runuser`, `timeout`, `mountpoint`, `getent`, `id` según se necesiten; y plantilla de repo fake con `bin/bootstrap.sh`)

Modificados:
- `host/versions.env` (`OPENSPEC_VERSION`, `AGENTS_PIPELINE_REPO`)
- `host/core/provision` (`refresh_agents_pipeline`)
- `host/core/bin/agent-host-setup` (pin y `prepare_tool openspec`)
- `host/core/bin/agent-host-setup-user` (paso, resumen)
- `modules/host/variables.tf`, `envs/prod/variables.tf` (default `agent_clis` + `openspec`)
- `tests/core/setup.bats` (entradas de `SETUP_INPUT` con el paso nuevo; fake `openspec`/`node` en `tests/fixtures/setup/tool`)
- `tests/static/repo-invariants.bats` (invariantes nuevas, ver Pruebas)
- `docs/operations.md`, `host/agents/README.md`

## Pasos de implementación (coder)

1. `host/versions.env`: agregar `OPENSPEC_VERSION=1.6.0` y `AGENTS_PIPELINE_REPO=MekiLabs/agents-pipeline` con comentarios.
2. Crear `host/agents/openspec/install.sh` según A; `chmod +x`.
3. Actualizar default `agent_clis` en ambos `variables.tf`; `terraform fmt`.
4. Crear `host/core/lib/pipeline.sh` según B.1 (sin acciones al sourcear, funciones con datos como argumentos, nada de `eval`).
5. Crear `host/core/bin/agent-host-pipeline` según B.2; `chmod +x`.
6. `host/core/provision`: `refresh_agents_pipeline` y su llamada tras `install_agent_clis`.
7. `agent-host-setup`: pin requerido, `prepare_tool openspec`.
8. `agent-host-setup-user`: `setup_pipeline`, línea en `STEPS`, resumen (`openspec` y `agents-pipeline`).
9. Fakes y `tests/core/pipeline.bats`; ajustar `tests/core/setup.bats` y `tests/fixtures/setup/tool` (versión `openspec` 1.6.0, `node`).
10. Invariantes estáticas en `tests/static/repo-invariants.bats`.
11. Documentación (ver abajo).
12. `make fmt` y `make check`; informar herramientas omitidas. Commits en inglés en la rama, sin push.

## Pruebas (bats con fakes, sin red ni AWS)

`tests/core/pipeline.bats` (HOME temporal, PATH con fakes primero, `git` real para operaciones locales; el fake `gh repo clone` copia con git real un repo fixture local habilitando `GIT_ALLOW_PROTOCOL=file` solo dentro del fake; el fake registra argv y entorno en JSON como `tests/fixtures/setup/tool`):
1. **Instalación limpia**: sin `~/.meki-pipeline/repo`, `gh auth` OK → `gh repo clone MekiLabs/agents-pipeline <tmp>/repo` llamado una vez, `repo/` creado por `mv`, bootstrap fake ejecutado con `MEKI_PIPELINE_REMOTE=https://github.com/MekiLabs/agents-pipeline.git`, `GIT_ALLOW_PROTOCOL=https`, `GIT_SSH_COMMAND=/bin/false`, `GIT_CONFIG_*` con ambos `insteadOf`, sin `GH_TOKEN`/`GITHUB_TOKEN` aunque el test los exporte; `node .../agents-pipeline.mjs brief pipeline` llamado; rc 0; salida contiene la versión.
2. **Idempotencia/refresco**: segunda ejecución → no clona; `git pull --ff-only` llamado una vez; bootstrap llamado de nuevo; rc 0. (El fake `git` intercepta `pull` registrándolo y delega el resto a git real.)
3. **Nunca SSH**: ningún registro contiene `git@github.com`/`ssh://` como argumento de transporte; un origin `git@github.com:MekiLabs/agents-pipeline.git` y uno `https://github.com/gsulloa/agents-pipeline.git` se normalizan a `https://github.com/MekiLabs/agents-pipeline.git` antes de bootstrap; si el bootstrap fake reescribe origin a SSH, el post-check lo restaura a HTTPS.
4. **Origin ajeno / credenciales en URL**: origin `https://github.com/other/agents-pipeline.git` o `https://user:tok@github.com/MekiLabs/agents-pipeline.git` → rc 1, bootstrap no ejecutado, origin intacto, el token no aparece en la salida.
5. **gh no autenticado / ausente / Node < 20 / deshabilitado**: rc 3, sin clone ni bootstrap, mensaje de `make setup`; salida de `gh auth status` no se imprime (el fake imprime un marcador `FAKE_TOKEN_MARKER` que no debe aparecer).
6. **Clone fallido**: fake `gh` sale 1 tras crear contenido parcial → rc 1, no queda `repo/` ni `.repo-clone.*`.
7. **Árbol sucio / pull no fast-forward**: pull omitido o fallido → aviso, bootstrap igualmente ejecutado; nunca se invoca `reset`, `stash`, `checkout`, `clean`.
8. **Verificación fallida**: `brief pipeline` rc 1 → rc 1 con mensaje.
9. **Symlinks**: `~/.meki-pipeline` o `repo` symlink hacia fuera de HOME → rc 1, nada escrito fuera.
10. **Lock**: lock tomado por otro proceso (`flock` en el test) → rc 3 sin efectos.
11. **Entry point root**: con fakes de `id` (uid 0), `getent`, `mountpoint`, `runuser` (valida `-u agent --`), `timeout` (valida `-k 10s 600`): el comando final es `env -i` con `HOME=/home/agent`, `PATH=/usr/local/bin:/usr/bin:/bin`, sin variables del llamador (`GH_TOKEN`, `AWS_PROFILE`, `BASH_ENV`); `mountpoint` falso → rc 3 sin `runuser`; `--user` con uid 0 → rc distinto de 0 y bootstrap no ejecutado; timeout 124 → rc 1.
12. **openspec installer**: fake `npm` con `ls -g --json` (versión distinta/igual) y fake `openspec --version` → instala con `install -g --ignore-scripts @fission-ai/openspec@1.6.0` solo cuando difiere; versión post-instalación incorrecta → rc 1; `OPENSPEC_VERSION` ausente → rc 1.

`tests/core/setup.bats`:
- Actualizar `SETUP_INPUT` de "assistant summary..." (7 `s`) y "full personal flow..." (insertar `e\n` para el paso nuevo antes de `org/repo`), con un fake de pipeline (`AGENTS_PIPELINE_REPO` y fakes `gh`/`node`) o `AGENTS_PIPELINE_REPO=` vacío según convenga; verificar que el resumen muestra `agents-pipeline` y `openspec`.
- Nuevo: `setup_pipeline` con gh `absent` → return 1 y mensaje de GitHub; con gh autenticado → 0.

`tests/static/repo-invariants.bats`:
- `host/core/provision` llama `agent-host-pipeline --provision` con `|| rc=$?` y después de `install_agent_clis`.
- `host/core/bin/agent-host-pipeline` contiene `runuser -u agent` y `env -i`; ningún archivo de `host/` contiene `git clone git@` ni `git@github.com:` salvo dentro de `pipeline.sh` como valor de `insteadOf`/allowlist.
- `host/agents/openspec/install.sh` usa `--ignore-scripts`; `host/versions.env` contiene `OPENSPEC_VERSION=1.6.0`; `agent_clis` default incluye `openspec` en ambos `variables.tf`.

Gate: `make check` (coder) y `make check-strict` (reviewer): shellcheck/shfmt de los scripts nuevos (sin extensión con shebang bash, incluidos automáticamente), terraform fmt/validate, tflint/trivy/checkov, `bats -r tests`.

## Documentación

- `docs/operations.md`:
  - Sección nueva "Agents pipeline y openspec": qué se instala, dónde (`/usr/bin/openspec`, `/home/agent/.meki-pipeline`), cuándo (provision no fatal si gh está autenticado; paso "Pipeline de agentes y openspec" de `make setup`; auto-update propio del pipeline), cómo verificar (comandos de aceptación), por qué no SSH, cómo congelar (`pin_version`) o deshabilitar (`AGENTS_PIPELINE_REPO=`), trade-off de cadena de suministro, y la opción no aplicada de `insteadOf` global.
  - "Logs and provisioning": mencionar el refresco del pipeline y que su resultado (`ready`/`pending`/`failed`) aparece en `make logs ARGS=provision` o en la salida de `make provision`.
  - "Interactive personal setup": agregar el paso 6 nuevo (renumerar "clonar repositorios" a 7) y `openspec` entre las herramientas reparables.
- `host/agents/README.md`: default `["claude-code","codex","gh","openspec"]`; nota de que openspec usa `--ignore-scripts`.

## Criterios de aceptación

Verificables en el repo (G2/G3):
1. `make check-strict` verde; tests nuevos cubren los casos 1–12 anteriores.
2. Ninguna ruta de código del host invoca transporte SSH hacia GitHub; el clone se hace con `gh repo clone` y la reescritura SSH de bootstrap queda neutralizada.
3. Provision no falla ni se cuelga cuando gh no está autenticado, no hay red o el home no está montado (rc 3/1 registrados como info/warn, tope 600 s).
4. Nada se ejecuta como root dentro de `~/.meki-pipeline`; todos los archivos creados pertenecen a `agent` con umask 077.
5. No se agregan secretos, recursos AWS, IAM, SG ni cambios a `runtime.service`.

En el host tras un despliegue autorizado (humano/orquestador, fuera de este pipeline):
6. `runuser -u agent -- bash -lc 'command -v openspec && openspec --version'` → `/usr/bin/openspec` y `1.6.0`.
7. `runuser -u agent -- bash -lc 'cd ~ && node ~/.meki-pipeline/current/bin/agents-pipeline.mjs brief pipeline; echo rc=$?'` → `rc=0`.
8. `git -C /home/agent/.meki-pipeline/repo remote get-url origin` → `https://github.com/MekiLabs/agents-pipeline.git`.
9. Una sesión nueva de Claude en un repo con el pipeline no muestra `MEKI_PIPELINE: NOT_INSTALLED`.
10. En un volumen nuevo, el pipeline queda instalado al completar el paso GitHub y el paso "Pipeline de agentes y openspec" de `make setup` (el login de GitHub es inherentemente humano); en una instancia recreada sobre un volumen ya autenticado queda instalado por provision sin pasos manuales.

## IAM, security groups y secretos (blast radius)

- **IAM:** sin cambios. La instancia no gana permisos; el clone usa la sesión personal de `gh` de `agent`.
- **Security groups:** sin cambios; sin ingress. Se usa el egress HTTPS existente a github.com y registry.npmjs.org (ya usado por gh/claude/codex/paseo). Se elimina la dependencia de egress 22.
- **Secretos:** ninguno nuevo; nada en repo, tfvars, plan ni state. El token de gh permanece en `/home/agent/.config/gh/hosts.yml` (volumen cifrado) y solo lo lee `gh` mediante el credential helper. No se usa el secreto SSM `gh_token`. `env -i` y `unset` evitan heredar `GH_TOKEN`/`GITHUB_TOKEN`/credenciales AWS. No se imprime la salida de `gh auth status`; no se registran URLs con userinfo (se rechazan). Salidas de provision (CloudWatch/SSM) contienen solo estado y versión.
- **Ejecución de código:** openspec se instala como root sin scripts de ciclo de vida (`--ignore-scripts`), igual nivel de confianza que los otros CLIs npm fijados. El pipeline ejecuta código del repo privado como `agent` (ver "Cadena de suministro").

## Costos y apagado

- **Costo AWS:** ninguno recurrente. El cambio de `host/` genera un nuevo objeto de bundle en S3 (KB) como cualquier cambio de host; el SSM `agent_clis` es un parámetro Standard sin costo. Transferencia saliente despreciable (clone de un repo pequeño, ~MB de npm).
- **Tiempo de provision:** primer clone + bootstrap estimado < 1–2 min; refrescos posteriores segundos. Tope duro 600 s dentro del `ssm_run 900` de `make provision`; recomendado mantener `make hold ARGS=1h` como ya documenta operations.md para provisiones largas.
- **Apagado:** sin cambios. No se crean holds, timers, servicios ni procesos persistentes; el paso del setup queda dentro de la lease de 60 min existente; el idle watcher y `max_uptime` no se modifican. Ningún recurso siempre encendido.

## Despliegue (fuera de este pipeline, solo con solicitud explícita)

`terraform plan` en `envs/prod` debe mostrar: actualización in-place de `aws_ssm_parameter.config["agent_clis"]`, nuevo `aws_s3_object.host_bundle` (create_before_destroy por cambio de hash, comportamiento habitual de cada cambio de `host/`) y actualización in-place de `bundle_key`. Ningún reemplazo de instancia, volumen, IAM ni SG; si aparece, detenerse. Luego `make provision` y `make setup` (paso nuevo) y verificar los criterios 6–9.

## Riesgos y preguntas abiertas (no bloqueantes)

- `bootstrap.sh` o `self-update` podrían cambiar en futuras versiones (p. ej. nuevo `remote set-url` o clone por otra ruta): las defensas por entorno (`GIT_ALLOW_PROTOCOL=https`, `GIT_SSH_COMMAND=/bin/false`, post-check de origin) hacen que falle rápido en vez de colgarse.
- `gh auth status` hace una llamada de red; acotado con `timeout 30`.
- Si el usuario prefiere un pin del pipeline gestionado por este repo en lugar del auto-update, sería un cambio posterior (no lo pide la issue).

PLAN: READY — `/Users/gabrielulloa/.paseo/worktrees/198rmpdt/agent-host-22/.claude/plans/22-preinstall-agents-pipeline.md`
