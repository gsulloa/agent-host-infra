# Issue #23: pin roto en la PWA, carga de secretos portable y seguimientos de las PR #21 y #24

## Handoff y estado

- Issue: https://github.com/gsulloa/agent-host-infra/issues/23 (leída completa con `gh issue view 23`).
- Plan: `.claude/plans/23-control-app-pin-docs.md` (este archivo, sin commitear).
- Rama: `fix/23-control-app-pin-docs`. Base: `main` (`a7cf2ce`). PR: pendiente.
- Rol: planner. Modelo: Claude `opus` (Claude Code, según MODELS.md). Etapa G1, ronda 0.
- Coder previsto: Claude `sonnet`. Reviewer: Claude `opus` (otro tier).
- Resultados previos: la app de control está desplegada en prod (#20, PR #21). La revisión de la PR #21
  (VERDICT WORKS, HEAD `59ca819`) dejó hallazgos Low/Nit. La revisión de la PR #24 (VERDICT WORKS, HEAD
  `a3ae8f3`) dejó el Low L6 sobre el reenvío de señales con `runuser`. El usuario confirmó en los logs de
  `/aws/lambda/agent-host-control` que todas las llamadas `action=pin` llegan con `"pinned": false`.
- Ninguna etapa de este plan opera AWS ni ejecuta Terraform mutante. El coder y el reviewer pueden usar
  `make check` / `make check-strict`, `bats`, `node`, `python3`, `bash` y `zsh` locales con fakes. El
  despliegue de la Lambda (cambian los estáticos y `APP_VERSION`) y la aceptación manual en el teléfono los
  hace el usuario o el orquestador con autorización expresa, **fuera** de este pipeline.

## Alcance

1. **Bug del pin (PWA)** en `lambda/control/static/app.js`:
   - capturar `event.target.checked` antes de `act()`;
   - revisar todos los listeners que leen valores de forma diferida dentro de `act` (incluidos los de hold);
   - impedir que `render()` o el polling (`tick` cada 5 s, `visibilitychange`, una respuesta de status
     obsoleta) pisen el interruptor mientras hay una acción en curso (incluido el `confirm` abierto y la
     petición en vuelo);
   - subir `APP_VERSION` de `"3"` a `"4"` en `app.py`, `app.js` y `sw.js`.
2. **Test que atrape el bug de verdad**: un harness en node que ejecuta `app.js` con un DOM mínimo (vía
   `node:vm`) y simula al usuario. Ya verifiqué que un prototipo con el `app.js` actual reproduce el bug:
   envía `PUT /api/pin {"pinned":false}`, no muestra el `confirm` y deja el interruptor en `false`.
   Además se añade una salvaguarda estática que funciona sin node.
3. **Carga de secretos portable** en `docs/control-app.md`: archivo temporal (`umask 077` + `mktemp`) que se
   pasa con `file://$tmp` y se borra de inmediato (`rm -P` con fallback a `rm -f`), con `AWS_PAGER=""`.
   La verificación muestra `Version`, la longitud y si el valor sigue en `REPLACE_ME`, sin imprimir el valor.
4. **Seguimientos de la PR #21**: comando explícito para el simulacro de revocación (`REPLACE_ME` sin
   `--value`), borrar `prod.tfplan` también si el apply se aborta, aviso de no pegar la salida de P2 (incluye
   el account ID), encabezado del test en `tests/static/control_handler_test.py` y la línea sin ajustar en
   la doc (`docs/control-app.md:272`).
5. **Tests estáticos y ejecutables de la doc** (`tests/static/control-app.bats`): prohíben `file:///dev/stdin`
   y `--value` en `docs/control-app.md`, exigen el método nuevo y **ejecutan** la función de la doc en
   `bash` y `zsh` con un `aws` falso.
6. **Seguimiento L6 de la PR #24**: corregir el texto de `docs/operations.md:361-368` y el comentario de
   `host/core/lib/pipeline.sh:19-24`. Decisión: **solo texto, sin trap** (justificación en "Diseño, parte D").

## Exclusiones

- Despliegue, `terraform plan/apply` y la carga real de secretos (humano/orquestador autorizado).
- Otras guías que todavía usan `--value` para secretos (`README.md:59-60`, `docs/operations.md:105-106`,
  `envs/prod/README.md:29-30`, `docs/remote-start.md:17-19` y `modules/remote_start/README.md:28-29`). Las dos
  últimas ponen `"$(openssl rand -hex 32)"` en argv y merecen el mismo método, pero la issue limita el
  alcance a `docs/control-app.md`. Se propone una issue de seguimiento (la crea el orquestador si el usuario
  lo pide). No se crea aquí.
- Cambios en la Lambda Python (`app.py`/`auth.py`/`ops.py`) más allá de `APP_VERSION`. El servidor ya
  procesa bien `pinned: true` (`test_pin`, `tests/static/control_handler_test.py:421`).
- Trap de reenvío de señales en `agent-host-pipeline`/`pipeline.sh` (ver parte D).
- Cambios de IAM, SG, KMS, red, Terraform o recursos.

## Evidencia relevada (lectura)

- `app.js:261-276` `act()`: `busy = true`, `setMessage("")`, **`render()`**, `await action()`; en `finally`,
  `busy = false` y `await tick()`.
- `app.js:159` `render()`: `el("pin-toggle").checked = s.pinned;` sin condición.
- `app.js:471-473`: `act(() => setPin(event.target.checked))`. El `checked` se lee después del `render()`
  de `act` y ya vale `s.pinned` (`false`). Por eso `setPin(false)`: sin `confirm` y con `PUT {pinned:false}`.
  Coincide con los logs de prod.
- Otros listeners:
  - chips de hold (`:462`): `Number(chip.dataset.seconds)` es un atributo estático que `render()` no cambia.
    Es correcto, pero se normaliza capturando el valor antes de `act` (consistencia y test).
  - `hold-form` (`:464-469`): ya lee `hold-hours`/`hold-minutes` antes de `act`. Es correcto.
  - `hold-clear` (`:470`): constante 0. `primary-btn` (`:452-458`): decide por `app.status.phase` antes de
    `act`. `stopHost` y `startHost` no leen el DOM. Es correcto.
  - `setHold` (`:322-338`): lee `app.status.limits` dentro de `act`, no el DOM. Es aceptable.
- Polling: `tick()` (`:227-259`) programa `schedule(5)`. `act()` no cancela el timer, así que un `tick`
  puede correr durante la petición en vuelo y llamar `render()`, que pisa el interruptor. También puede
  ocurrir que un `tick` iniciado antes de la acción resuelva **después** del `tick` final de `act` con un
  status obsoleto (`pinned:false`). `visibilitychange` (`:475-481`) también lanza `tick()` en cualquier
  momento. `window.confirm` es síncrono en el navegador, así que con el `confirm` abierto no corre JS. El
  riesgo real es el `render()` de `act` justo antes del `confirm` y los `tick` durante o después de la
  petición.
- Versiones: `APP_VERSION = "3"` (`lambda/control/app.py:21`), `const VERSION = "3"` (`app.js:3`),
  `const CACHE = "ah-v3"` (`sw.js:3`). Ya los comparan `control-app.bats:103-116` y
  `control_handler_test.py:568-572`.
- Gate: `scripts/check.sh` ejecuta `bats -r tests`; no verifica `node`. `python3` se usa sin `available`.
  `make check-strict` exporta `STRICT=1` (bats lo hereda). En esta estación: node v24.15.0, bats
  (homebrew), bash 5.2, `/bin/bash` 3.2 y `/bin/zsh`.
- Doc actual: `docs/control-app.md:103-115` usa `--cli-input-json file:///dev/stdin`, que falla en macOS.
  El test `control-app.bats:212-220` **exige** `file:///dev/stdin` (hay que invertirlo).
  `docs/control-app.md:219-221` (simulacro) dice "with the same stdin method". `:90-92` borra el plan solo
  tras el apply. `:47-52` (P2) imprime un ARN con el account ID. `:272` es una línea larga sin ajustar.
- `tests/static/control_handler_test.py:301-307`: el test nuevo de la PR #21 quedó bajo `# 5` y
  `test_placeholder_or_short_secrets_always_fail_closed` (el #5 original, `:308`) perdió su encabezado.
- L6: `host/core/bin/agent-host-pipeline:54` ejecuta `timeout -k 10s 600 runuser -u agent -- … bash … --user`.
  `runuser` con un uid distinto de 0 hace `setsid()` y, ante un SIGTERM, solo señala al PID directo (el bash
  `--user`). Ese bash espera en primer plano la subshell `pipeline_install() ( … )` (`pipeline.sh:208`) sin
  trap, así que la subshell y el `timeout` interno quedan huérfanos hasta su propio tope. El comentario
  `pipeline.sh:19-24` y `docs/operations.md:363-366` dicen que la señal del timeout externo se reenvía y que
  no queda nada con el lock. Eso es falso para el timeout externo y cierto para Ctrl-C en `make setup`
  (SIGINT al grupo de primer plano).

## Diseño

### Parte A: fix del pin en `lambda/control/static/app.js`

1. `const VERSION = "4";`.
2. Estado nuevo en `app`: `seq: 0`, un contador de generación de lecturas de status.
3. `render()`: sustituir la línea 159 por:

   ```js
   const pinToggle = el("pin-toggle");
   pinToggle.disabled = app.busy;
   // While an action runs, the switch shows the user's choice; the final tick
   // of act() restores the server state.
   if (!app.busy) {
     pinToggle.checked = s.pinned;
   }
   ```

4. `tick()`: descartar resultados obsoletos.

   ```js
   async function tick() {
     if (document.visibilityState !== "visible") {
       return;
     }
     const seq = ++app.seq;
     try {
       const result = await api("GET", "/api/status");
       if (seq !== app.seq) {
         return; // a newer tick or an action owns rendering and scheduling
       }
       … (401 / !200 como hoy) …
       app.status = result.data;
       if (app.status.phase === "runtime_starting") {
         await refreshHost();
         if (seq !== app.seq) {
           return;
         }
       } else { … como hoy … }
       … resto igual (failures = 0, offline, render, schedule) …
     } catch (error) {
       if (seq !== app.seq) {
         return;
       }
       … como hoy …
     }
   }
   ```

   Un `tick` descartado no programa nada: el `tick` más nuevo (o el `finally` de `act`) es dueño de
   `schedule`, así que no hay doble polling ni polling perdido.
5. `act()`: al empezar, pausar el polling e invalidar las lecturas en vuelo.

   ```js
   app.busy = true;
   app.seq += 1;                 // discard status reads started before the action
   window.clearTimeout(app.timer);
   app.timer = null;
   setMessage("");
   render();
   ```

   El `finally` queda igual (`busy = false; await tick();`). Ese `tick` relee el status y reprograma el
   polling. Si un `visibilitychange` lanza un `tick` durante la acción, su `render()` no toca el interruptor
   (`busy`) y su resultado se descarta si llega después del `tick` final.
6. Listeners en `bind()`: capturar todos los valores antes de `act`.

   ```js
   chip.addEventListener("click", () => {
     const seconds = Number(chip.dataset.seconds);
     act(() => setHold(seconds));
   });
   …
   el("pin-toggle").addEventListener("change", (event) => {
     const want = event.target.checked; // read before act(): render() resets the switch
     act(() => setPin(want));
   });
   ```

   `hold-form`, `hold-clear` y `primary-btn` ya cumplen y no cambian.
7. `setPin()` no cambia. Si se cancela el `confirm`, pone `checked = false`. Con un error distinto de 200,
   pone `checked = !pinned` y muestra el mensaje. El `tick` final corrige con el estado real. Un 401 lleva al
   login.
8. `APP_VERSION = "4"` en `lambda/control/app.py:21` y `const CACHE = "ah-v4";` en `sw.js:3`. Así el SW
   invalida su caché y el teléfono recibe el `app.js` nuevo. `app.js` tiene `max-age=300`; el SW sirve desde
   la caché versionada.

No se usan `innerHTML`, storage ni hosts externos, así que se mantienen los invariantes de
`control-app.bats:40-43`.

### Parte B: harness DOM en node (`tests/static/control_app_dom_test.mjs`)

Es un script ESM autocontenido. Solo usa `node:vm`, `node:fs`, `node:path`, `node:url` y
`node:assert/strict`. No usa `node:test` ni dependencias npm. Se ejecuta con
`node tests/static/control_app_dom_test.mjs` y devuelve exit 0 si todo pasa o 1 con el nombre del caso que
falla. Vive fuera de `lambda/control`, así que no entra en el zip de la Lambda (`archive_file` usa
`source_dir = lambda/control`).

Cada caso crea un entorno nuevo (`vm.createContext`) y vuelve a ejecutar `app.js`:

- **Elementos**: `document.getElementById(id)` crea bajo demanda un elemento falso con `id`, `textContent`,
  `checked`, `value`, `disabled`, `max`, `dataset`, `classList.toggle(name, force)` (guarda el estado
  `hidden`), `addEventListener(type, fn)`, `querySelectorAll()` (devuelve los chips para `hold-chips`),
  `replaceChildren()`, `append()` y un helper `dispatch(type, init)` que arma un evento con `target` y
  `preventDefault`. `hold-chips` se crea por adelantado con cuatro chips (`dataset.seconds` = 1800, 3600,
  7200 y 14400), porque `bind()` los recorre en `init()`.
- **Interacción realista**: para simular un clic en el interruptor, el harness pone primero
  `toggle.checked = !toggle.checked` y después despacha `change`, como hace el navegador.
- **`document`**: `visibilityState: "visible"`, `addEventListener` que guarda los listeners (para disparar
  `visibilitychange`) y `createElement`.
- **`window`**: `setTimeout`/`clearTimeout` con un registro de timers pendientes que el test puede ejecutar a
  mano (no corren solos), `confirm` configurable que registra los mensajes, `location: {hash: "",
  pathname: "/"}` y `history.replaceState`. `navigator: {}` (sin `serviceWorker` ni `clipboard`).
- **`fetch` falso**: guarda `[method, path, JSON body]` y responde según un servidor en memoria
  (`pinned`, `phase: "runtime_starting"`, costos y límites como los de `_status` en `app.py`, y
  `/api/host` con `health: "healthy"`). `PUT /api/pin` actualiza `pinned` y responde 200 (o el código
  configurado). `POST /api/hold` responde 200. Admite **respuestas diferidas**: el test puede "retener" la
  próxima respuesta de una ruta y resolverla después, para simular una petición en vuelo o un status
  obsoleto.
- **`flush()`**: unas 20 iteraciones de `await new Promise((r) => setImmediate(r))`, para drenar las
  microtareas y las promesas encadenadas.

Casos (cada uno con nombre en la salida):

1. **Activar el pin envía `true` y pide confirmación**: con el servidor en `pinned:false`, tras el init el
   interruptor está en `false`. Clic con `confirm → true`. Se espera exactamente un `PUT /api/pin` con
   `{"pinned":true}`, un `confirm` cuyo texto incluye `$1.97` (de `pin_daily_usd`) y, después del `tick`
   final, `checked === true` y `disabled === false`. **Falla con el `app.js` actual** (verificado con el
   prototipo: `{"pinned":false}`, 0 confirms y `checked` en `false`).
2. **Desactivar el pin envía `false` sin confirmación**: con el servidor en `pinned:true`, clic. Se espera
   `PUT {"pinned":false}`, 0 confirms y al final `checked === false`.
3. **Cancelar el `confirm` no llama a la API**: `confirm → false`. Se espera ningún `PUT /api/pin` y
   `checked === false`.
4. **El polling no pisa el interruptor con la petición en vuelo**: retener la respuesta de `PUT /api/pin`.
   Clic para activar y `flush()`. Con el PUT pendiente: (a) no queda ningún timer de polling pendiente
   (`act` lo canceló), o, si el test ejecuta los timers pendientes, el interruptor no cambia; (b) despachar
   `visibilitychange` (el servidor aún dice `pinned:false`) y `flush()`. Debe quedar `checked === true` y
   `disabled === true`. Luego resolver el PUT y `flush()`: queda `checked === true`, `disabled === false` y
   hay exactamente un timer de polling programado.
5. **Un status obsoleto no revierte el interruptor**: retener la próxima respuesta de `GET /api/status`.
   Disparar `visibilitychange` (queda un `tick` en vuelo con `pinned:false`). Clic para activar y `flush()`.
   El PUT y el `tick` final completan con `pinned:true`. Al resolver al final la respuesta retenida
   (`pinned:false` capturado antes) y hacer `flush()`, debe seguir `checked === true`.
6. **Error del servidor revierte y explica**: `PUT /api/pin` responde 502. Tras el clic de activación
   (`confirm → true`), queda `checked === false` y el elemento `message` tiene `"Error de AWS."` y no está
   `hidden`.
7. **Hold lee los valores al hacer clic**: (a) clic en el chip de 3600 da `POST /api/hold {"seconds":3600}`;
   (b) poner `hold-hours = "1"` y `hold-minutes = "30"`, despachar `submit` y cambiar de inmediato
   (síncrono) los inputs a `"0"`. Debe enviarse `{"seconds":5400}`.
8. **Versión visible**: el texto del elemento `version` es igual a `APP_VERSION`, leído de
   `lambda/control/app.py` con una regex desde el propio script.

El script resuelve las rutas relativas a su ubicación (`import.meta.url`) y no escribe archivos.

### Parte C: doc de secretos y seguimientos de la PR #21 (`docs/control-app.md`)

1. Al inicio de "### Before the apply (read-only)" añadir: "Run `export AWS_PAGER=""` once in this
   shell: the AWS CLI pager (`less`) can hide errors and output." Los bloques siguientes no cambian, salvo lo
   que se indica abajo.
2. **P2** (`:44-53`): añadir "The output contains the account ID inside the ARN: check it, but do not paste
   it anywhere (like P1)."
3. **P5/P6** (`:78-92`): el plan guardado embebe el state previo, que ya contiene secretos reales de otros
   parámetros (#18). Indicar que se borre siempre: si se rechaza en P5, si el apply falla y si se aborta.
   Comando de P6:

   ```sh
   terraform -chdir=envs/prod apply prod.tfplan; rm -f envs/prod/prod.tfplan
   ```

   Añadir la frase: "If you stop after P5 or interrupt the apply, still run `rm -f envs/prod/prod.tfplan`."
4. **Paso 7** (reemplaza `:96-115`). Texto: los valores se generan localmente y se escriben en un archivo
   temporal privado (`umask 077`, `mktemp`), que el AWS CLI lee con `file://` y que se borra en cuanto
   vuelve (`rm -P` donde exista, si no `rm -f`). El valor nunca pasa por argv, el historial ni la pantalla;
   solo se imprime la `Version`. Se mantienen la explicación de `openssl rand -hex 32` (64 hex, por encima
   del mínimo de 32, sin espacios) y "Do not use `set -x`". Añadir: "Works in zsh (macOS) and bash (Linux).
   Reading the JSON from standard input fails on macOS (`Invalid JSON received`), so the helper uses a
   private temporary file." La prosa no debe contener el literal del patrón viejo: el test lo prohíbe en
   todo el archivo.

   Bloque exacto. Lo validé con un `aws` falso en bash 5.2, `/bin/bash` 3.2 y zsh: crea el archivo con modo
   0600, el JSON es válido y `TMPDIR` queda vacío.

   ```sh
   put_control_secret() (
     umask 077
     name=$1
     case $name in
     /agent-host/control/token | /agent-host/control/session_key) ;;
     *) echo 'unknown parameter' >&2; exit 2 ;;
     esac
     if [ "${2-}" = --placeholder ]; then
       value=REPLACE_ME
     else
       value=$(openssl rand -hex 32) || exit 1
       [[ "$value" =~ ^[0-9a-f]{64}$ ]] || { echo 'openssl failed' >&2; exit 1; }
     fi
     tmp=$(mktemp) || exit 1
     trap 'rm -P -- "$tmp" 2>/dev/null || rm -f -- "$tmp"' EXIT
     trap 'exit 130' INT TERM HUP
     printf '{"Name":"%s","Type":"SecureString","KeyId":"alias/agent-host","Overwrite":true,"Value":"%s"}' \
       "$name" "$value" >"$tmp"
     rc=0
     AWS_PAGER="" aws ssm put-parameter --cli-input-json "file://$tmp" --query Version --output text || rc=$?
     rm -P -- "$tmp" 2>/dev/null || rm -f -- "$tmp"
     exit "$rc"
   )
   put_control_secret /agent-host/control/token
   put_control_secret /agent-host/control/session_key
   unset -f put_control_secret
   ```

   Notas para la doc (una o dos frases): el cuerpo `( … )` corre en una subshell, así que `value` y `tmp`
   desaparecen al salir y el `trap` borra el archivo aunque se interrumpa. `printf` es un builtin, así que el
   valor no aparece en `ps`. `rm -P` sobrescribe en macOS; en Linux no existe y se usa `rm -f`. En SSD o
   APFS la sobrescritura no está garantizada: el archivo vive milisegundos con modo 0600 dentro del
   `TMPDIR` del usuario.
5. **Paso 8** (verificación, reemplaza `:117-126`):

   ```sh
   for p in token session_key; do
     AWS_PAGER="" aws ssm get-parameter --with-decryption --name "/agent-host/control/$p" \
       --query "[Parameter.Name, Parameter.Version, length(Parameter.Value), Parameter.Value == 'REPLACE_ME']" \
       --output text
   done   # /agent-host/control/<p>  2  64  False
   AWS_PAGER="" aws ssm describe-parameters --parameter-filters Key=Name,Option=BeginsWith,Values=/agent-host/control/ \
     --query 'Parameters[].[Name,KeyId,Version]' --output table   # KeyId alias/agent-host
   ```

   Explicar que la última columna es `True` si el valor sigue siendo el placeholder (paso 7 no aplicado) y
   que el valor nunca se imprime. Se usa un literal JMESPath con comillas simples dentro de comillas dobles
   del shell, que es válido en el CLI v2.
6. **Token al portapapeles** (`:147-150`): anteponer `AWS_PAGER=""` al comando `aws ssm get-parameter …`.
7. **Simulacro de revocación** (`:219-221`), reescrito con comandos explícitos:

   ```sh
   # define put_control_secret again from step 7 first
   put_control_secret /agent-host/control/token --placeholder   # new links now fail
   put_control_secret /agent-host/control/session_key           # phone logged out within 5 minutes
   put_control_secret /agent-host/control/token                 # fresh token, then link again
   unset -f put_control_secret
   ```

   Indicar que se compruebe con el paso 8 (`True` tras el placeholder y `False` al final).
8. "Rotation and revocation" (`:236-244`): "To revoke without an apply, run the revocation drill commands
   (`--placeholder` on the token, rotate `session_key`)."
9. `:272`: ajustar a ~80 columnas: "Polling and SSM commands do not count as activity for the watcher." en
   una línea y "The CMK already exists, so there is no extra key cost. With" en la siguiente, como el resto
   del documento.
10. La doc no debe contener `--value` en ninguna parte ni `file:///dev/stdin` como literal.

### Parte D: L6 (`runuser` y reenvío de señales): decisión, solo texto

**Decisión: corregir el texto y no añadir el trap.**

Justificación:

- Un trap en `mode_user` no basta. Bash difiere los traps mientras espera un hijo en primer plano, y la
  subshell `pipeline_install` corre en primer plano. Para que funcione hay que reestructurar `mode_user` (o
  `pipeline_install`) a `& wait`, preservar el stdin explícito (`<&0`) y los códigos de retorno 0/1/3, y
  reenviar al **grupo** (`kill -TERM 0`), porque la subshell anidada del bootstrap (`pipeline.sh:171-175`) y
  la sustitución de comando de la verificación (`:192`) son hijos de la subshell y también quedarían
  huérfanos. Además, `timeout` crea su propio grupo y depende de los traps de `_pipeline_run` de cada nivel.
  Es un cambio en una ruta de privilegios (root → `runuser` → agent) con pruebas de señales sensibles a
  tiempos, fuera del tema de esta issue (la app de control).
- El impacto es acotado y ya está mitigado: con L2, el peor camino interno suma ≤ 540 s frente a los 600 s
  externos (lo fija el test `pipeline.bats:163`), así que el timeout externo no debería dispararse. Si se
  dispara, los huérfanos terminan dentro de su propio tope (≤ 245 s por paso) y la corrida siguiente devuelve
  rc 3 "refresco en curso", sin corromper nada.
- Si se quiere el trap, va en una issue aparte con su propio plan y pruebas de señales. El orquestador puede
  proponerla.

Texto nuevo:

- `host/core/lib/pipeline.sh:19-24` (comentario, inglés como el resto del archivo):

  ```bash
  # Run a long command under `timeout`, in the background, so that a SIGINT/SIGTERM/
  # SIGHUP delivered to this shell reaches it at once (bash defers traps while a
  # foreground child runs); timeout forwards it to the command and its group.
  # This covers Ctrl-C in `make setup`, where SIGINT reaches the whole foreground
  # group. It does not cover the outer timeout of `agent-host-pipeline --provision`:
  # runuser starts a new session and signals only the top-level `--user` bash, so
  # the running step survives until its own limit and the next run reports a
  # refresh in progress (rc 3). The inner budget keeps that outer limit from firing.
  # The refresh lock fd is closed for the child so a process that detaches
  # (e.g. `git gc --auto`) cannot keep the lock after we exit.
  ```

- `docs/operations.md:363-366`, reemplazar desde "Long commands run through `timeout`; …" hasta "… so nothing
  is left holding the lock." por:

  > Long commands run through `timeout`, and their refresh lock fd is closed for their children. Ctrl-C in
  > `make setup` reaches them and nothing is left holding the lock. The outer 600 s limit of provision is
  > not expected to fire, because the inner budget stays below it. If it fires, `runuser` signals only the
  > top-level shell: the running step keeps going until its own limit (at most about 245 s) and the next
  > refresh is skipped with "refresh in progress" (exit code 3), without corrupting anything.

  La frase siguiente ("Short Git commands … milliseconds.") y el resto quedan igual.

Sin cambios de código ni de tests en `pipeline.sh`/`agent-host-pipeline` (solo el comentario).
`shellcheck`/`shfmt` no se ven afectados por un comentario.

### Parte E: tests

`tests/static/control-app.bats`:

1. **Nuevo**: `@test "PWA sends the pin and hold values the user chose and polling never overrides the switch"`

   ```bash
   if ! command -v node >/dev/null 2>&1; then
   	skip "node not installed (make check-strict requires it)"
   fi
   run node tests/static/control_app_dom_test.mjs
   [ "$status" -eq 0 ]
   ```

2. **Nuevo (estático, funciona sin node)**: `@test "PWA listeners read the DOM before act()"`
   - `run grep -nE 'act\([^;]*event\.' lambda/control/static/app.js` → `status -eq 1` (ningún `act(...)`
     lee `event.*` en diferido).
   - `run grep -nE 'act\(\(\) => [a-zA-Z]+\([^)]*(\.checked|\.value|dataset)' lambda/control/static/app.js`
     → `status -eq 1` (ninguna lectura del DOM dentro de la flecha de `act`).
   - `grep -qF 'const want = event.target.checked;' lambda/control/static/app.js`.
   - `grep -qE 'if \(!app\.busy\) \{' lambda/control/static/app.js` y
     `grep -qF 'pinToggle.disabled = app.busy;' lambda/control/static/app.js`.
3. **Modificar** `@test "activation docs never print or inline secrets"` (`:212-220`):
   - quitar `grep -q 'file:///dev/stdin' "$f"`;
   - `run grep -nF 'file:///dev/stdin' "$f"` → `status -eq 1`;
   - `run grep -nE -- '--value' "$f"` → `status -eq 1` (cubre `--value` y `--value=`; hoy no hay otros usos
     en la doc);
   - `grep -qF 'umask 077' "$f"`, `grep -qF 'tmp=$(mktemp)' "$f"`, `grep -qF '"file://$tmp"' "$f"`,
     `grep -qF 'rm -P --' "$f"`, `grep -qF 'AWS_PAGER=""' "$f"`;
   - `grep -qF "Parameter.Value == 'REPLACE_ME'" "$f"` y `grep -qF 'length(Parameter.Value)' "$f"`;
   - `grep -qF -- '--placeholder' "$f"`;
   - `grep -qF 'rm -f envs/prod/prod.tfplan' "$f"`;
   - se mantienen `DenyControlAppSecrets` y `Plan: 14 to add, 0 to change, 0 to destroy`.
4. **Nuevo**: `@test "documented secret helper works in bash and zsh without argv, pager or leftovers"`
   - Extraer la función de la doc:
     `awk '/^ *put_control_secret\(\) \($/,/^ *\)$/' docs/control-app.md > "$BATS_TEST_TMPDIR/helper.sh"`.
     Comprobar que no está vacío y que contiene `put-parameter`.
   - Crear `"$BATS_TEST_TMPDIR/bin/aws"` (heredoc, `chmod +x`) que:
     - falla con 9 si `AWS_PAGER` no está definido y vacío (`[ "${AWS_PAGER-unset}" = "" ]`);
     - exige `ssm put-parameter`, `--query Version` y `--output text`, y toma la ruta de
       `--cli-input-json file://…`;
     - con `python3 -I`: verifica modo `0o600`, JSON válido, `Type == SecureString`,
       `KeyId == alias/agent-host`, `Overwrite is True` y `Name` en la allowlist; que `Value` sea 64 hex o
       `REPLACE_ME`, y que `Value` **no** aparezca en ningún argumento de argv (se pasa `"$@"` al script);
       escribe en `$FAKE_AWS_LOG` `ok <name> <len>` (nunca el valor);
     - imprime `2` y sale con `${FAKE_AWS_RC:-0}`.
   - Para cada shell en `bash` y `zsh` (`zsh` solo si existe; en macOS siempre está), con
     `PATH="$BATS_TEST_TMPDIR/bin:$PATH"` y `TMPDIR` vacío y propio:
     - `run $sh -c 'source "$1"; put_control_secret /agent-host/control/token && put_control_secret /agent-host/control/session_key' _ helper.sh`
       → `status 0`, la salida tiene exactamente dos líneas `2`, el log tiene `ok /agent-host/control/token 64`
       y `ok /agent-host/control/session_key 64`, y `TMPDIR` queda vacío (`[ -z "$(ls -A "$tmpdir")" ]`);
     - `--placeholder` → log `ok /agent-host/control/token 10`;
     - nombre inválido (`/agent-host/common/gh_token`) → `status 2`, ningún registro nuevo en el log y
       `TMPDIR` vacío;
     - `FAKE_AWS_RC=255` → status distinto de 0 y `TMPDIR` vacío (se borra también si falla).
   - El test usa `openssl` real (local, sin red). Si falta `openssl`, `skip` (está en macOS y en las distros
     comunes).

`tests/static/control_handler_test.py`:

5. Nit de encabezados: cambiar el comentario de `:300` de `# 5` a `# 4b` (el trim pertenece al login, #4) y
   añadir `# 5` encima de `test_placeholder_or_short_secrets_always_fail_closed` (`:308`). Sin cambios de
   lógica. `test_all_static_files_are_present_and_versions_match` sigue comparando `APP_VERSION` con `sw.js`.

`scripts/check.sh`:

6. En el bloque `if [[ -d tests ]]`, dentro de `if available bats; then`, antes de `bats -r tests`, añadir
   `available node || true`. Sin node, el modo normal imprime `AVISO: falta node; comprobación omitida` y
   el test DOM hace `skip`. En `make check-strict`, la falta de node es un error. Esto endurece el gate,
   no lo relaja. Comentario de una línea: "node runs the PWA DOM test (tests/static/control_app_dom_test.mjs)."

`tests/README.md`:

7. En la entrada de `control-app.bats`/`control_handler_test.py`, añadir que `control_app_dom_test.mjs`
   ejecuta `app.js` con un DOM mínimo en node (pin y hold con los valores elegidos, polling y status
   obsoleto sin pisar el interruptor). Añadir también que la función de secretos de la doc se ejecuta en
   bash y zsh con un `aws` falso.

## Archivos

| Archivo | Cambio |
| --- | --- |
| `lambda/control/static/app.js` | `VERSION "4"`, `seq`, `render` respeta `busy`, `tick` descarta lo obsoleto, `act` pausa el polling, listeners capturan valores |
| `lambda/control/app.py` | `APP_VERSION = "4"` (solo esa línea) |
| `lambda/control/static/sw.js` | `CACHE = "ah-v4"` |
| `tests/static/control_app_dom_test.mjs` | nuevo harness node (8 casos) |
| `tests/static/control-app.bats` | 3 tests nuevos y el de la doc invertido/ampliado |
| `tests/static/control_handler_test.py` | encabezados `# 4b` / `# 5` |
| `scripts/check.sh` | `available node` en el bloque de tests |
| `tests/README.md` | cobertura nueva |
| `docs/control-app.md` | `AWS_PAGER`, P2, borrado de `prod.tfplan`, pasos 7-8, portapapeles, simulacro, rotación, línea `:272` |
| `docs/operations.md` | texto L6 (`:363-366`) |
| `host/core/lib/pipeline.sh` | solo el comentario `:19-24` |

Ningún `.tf`, `tfvars`, IAM, SG, secreto ni state.

## Pasos de implementación (coder)

1. Confirmar la rama `fix/23-control-app-pin-docs` en el worktree `agent-host-23`, con HEAD sobre `a7cf2ce`.
2. Escribir primero `tests/static/control_app_dom_test.mjs` y ejecutarlo contra el `app.js` **sin cambios**:
   debe fallar al menos en los casos 1, 4 y 5. Anotar la salida para la PR (prueba de que el test atrapa el
   bug).
3. Aplicar la Parte A a `app.js` y subir la versión en `app.py` y `sw.js`. Volver a ejecutar el harness: los
   8 casos en verde.
4. Commit: `fix(control): send the chosen pin state and keep polling off the switch` (`app.js`, `app.py`,
   `sw.js`, el harness, los tests nuevos 1-2 de la Parte E en el bats, `check.sh` y la línea del README de
   tests).
5. Aplicar la Parte C a `docs/control-app.md` y los tests 3-4 y 5 de la Parte E. Ejecutar
   `bats tests/static/control-app.bats` y `python3 tests/static/control_handler_test.py`.
6. Commit: `docs(control): load secrets through a private temp file and close PR #21 follow-ups`.
7. Aplicar la Parte D (comentario y doc).
8. Commit: `docs(pipeline): state that the outer timeout signal is not forwarded through runuser`.
9. `make fmt` (afecta solo a Bash/Terraform) y `make check`; si están todas las herramientas,
   `make check-strict`. Informar las omisiones. No hacer push, PR ni merge.

Sin líneas `Co-Authored-By` si el remote es de la organización `in-ventures`. Este repo es
`gsulloa/agent-host-infra`, así que se aplica el trailer del harness, salvo que el orquestador indique otra
cosa.

## Criterios de aceptación

- [ ] El harness node falla con el `app.js` de `main` (casos 1, 4 y 5) y pasa con el fix (evidencia en la
      PR).
- [ ] Activar el pin envía `{"pinned":true}` tras un `confirm` con el costo. Desactivar envía
      `{"pinned":false}` sin `confirm`. Cancelar no llama a la API.
- [ ] Ni el polling, ni `visibilitychange`, ni un status obsoleto pisan el interruptor durante la acción.
      El interruptor queda deshabilitado mientras `busy` y al final refleja el servidor.
- [ ] Ningún listener lee `event.*`, `.checked`, `.value` ni `dataset` dentro de la función pasada a `act`
      (test estático).
- [ ] `APP_VERSION`, `VERSION` y `CACHE` valen `4`/`ah-v4` y los tests de sincronía pasan.
- [ ] `docs/control-app.md` no contiene `file:///dev/stdin` ni `--value`. Usa `umask 077` + `mktemp` +
      `file://$tmp` + borrado inmediato (`rm -P` o `rm -f`) y `AWS_PAGER=""`. La función documentada se
      ejecuta en bash y zsh con un `aws` falso sin valores en argv y sin dejar archivos.
- [ ] La verificación imprime nombre, `Version`, longitud y `True`/`False` de `REPLACE_ME`, nunca el valor.
- [ ] Seguimientos de la PR #21: simulacro con `--placeholder` (sin `--value`), `rm -f envs/prod/prod.tfplan`
      siempre, aviso en P2, encabezados del test y línea `:272` ajustada.
- [ ] L6: el comentario de `pipeline.sh` y `docs/operations.md` ya no afirman que el timeout externo se
      reenvía. Describen el comportamiento real y su cota.
- [ ] `make check-strict` en verde (con node presente).
- [ ] Pendiente humano tras un despliegue autorizado (no bloquea el merge): en el teléfono, el pin se activa
      y desactiva, la etiqueta `IdleShutdown` pasa a `disabled`/`enabled` y aparece la confirmación de
      costo. Los logs muestran `"pinned": true` al activar. Ejecutar los pasos 7 y 8 reales en macOS (zsh)
      y, si se puede, en Linux (bash).

## Pruebas (sin red ni AWS)

- `node tests/static/control_app_dom_test.mjs`: 8 casos. Antes del fix, ejecutarlo contra `main` para
  demostrar que falla.
- `bats tests/static/control-app.bats`: incluye el harness, el test estático de listeners, la doc
  invertida y la función de secretos ejecutada en bash y zsh.
- `python3 tests/static/control_handler_test.py`: sin cambios de lógica; versiones sincronizadas.
- `bats tests/core/pipeline.bats`: sin cambios; debe seguir en verde (solo cambia un comentario).
- `make check-strict`: completo.
- Las pruebas de la función de secretos solo cubren el lado local (archivo, permisos, argv, pager,
  limpieza). La aceptación del CLI real en macOS es humana (pendiente arriba).

## IAM, security groups y secretos (blast radius)

- **IAM**: sin cambios. La Lambda conserva exactamente sus permisos (`CreateTags` limitado a
  `IdleShutdown`). El fix de la PWA solo hace que la petición lleve el valor correcto.
- **SG / red**: sin cambios; sin ingress.
- **Secretos**: ningún secreto en el repo, los tests ni el plan. El harness y el `aws` falso usan valores
  generados localmente que no salen de `BATS_TEST_TMPDIR` y no se imprimen (el log solo guarda nombre y
  longitud). Procedimiento nuevo: el valor vive milisegundos en un archivo 0600 del `TMPDIR` del usuario
  (en macOS `/var/folders/...`, privado por usuario; en Linux puede ser `/tmp` compartido, protegido por
  0600 y un nombre aleatorio), y se borra siempre, incluso si el CLI falla o hay una interrupción. Riesgo
  residual: en SSD/APFS, `rm -P` no garantiza la sobrescritura física; un atacante necesitaría acceso local
  como el mismo usuario o root en esa ventana. Es menor que el riesgo actual del procedimiento roto, que
  deja `REPLACE_ME` e incita a improvisar con `--value` (argv e historial).
- `--placeholder` solo escribe el literal `REPLACE_ME` en los dos nombres de la allowlist. Es la revocación
  documentada (fail-closed en `auth.secret_usable`).
- **Pin**: tras el fix, el pin vuelve a funcionar, y un pin olvidado mantiene la máquina encendida sin max
  uptime (ver costos). El `confirm` con el costo diario y el banner se mantienen.

## Costos y apagado

- Este cambio no crea recursos ni costo recurrente. Desplegar la Lambda nueva es un update in-place de
  `aws_lambda_function.control` por `source_code_hash` (solo cambian los estáticos y `APP_VERSION`), sin
  reemplazos.
- Con el pin funcionando otra vez, un host fijado cuesta ≈ $1.97/día (≈ $59/mes en `m7g.large`), por encima
  del presupuesto de $10. El costo sigue documentado, el `confirm` lo muestra y el banner avisa. Apagado:
  desactivar el pin (desde la app o con `make pin ARGS=off`) devuelve el apagado por inactividad y por max
  uptime. El polling de la app no cuenta como actividad.
- La parte L6 no cambia el comportamiento; solo documenta el caso de huérfanos acotado (≤ ~245 s) sin
  costo adicional.

## Despliegue (fuera de este pipeline, solo con solicitud explícita)

Tras el merge, el usuario o el orquestador autorizado: `terraform -chdir=envs/prod plan -out=prod.tfplan`.
Se espera `~ update in-place` en `module.control_app[0].aws_lambda_function.control`, más un objeto de
bundle nuevo (create-before-destroy, como en PR anteriores), porque el comentario de `pipeline.sh` cambia
`host/`. Cualquier otro replace o destroy bloquea el apply. Después: `rm -f envs/prod/prod.tfplan`. En el teléfono,
reabrir la PWA (el SW `ah-v4` reemplaza la caché) y comprobar el pin.

## Riesgos y preguntas abiertas (no bloqueantes)

- Exigir `node` en `make check-strict` es nuevo. El host y esta estación lo tienen. Si el orquestador
  prefiere no endurecer el gate, la alternativa es dejar solo el `skip` (y el test estático cubre el patrón).
  Se recomienda exigirlo, porque sin node el test que atrapa el bug no se ejecuta.
- `zsh` puede faltar en Linux: el test lo omite allí y siempre ejecuta `bash`.
- Issue de seguimiento sugerida: migrar al mismo método las guías que siguen usando `--value`
  (`docs/remote-start.md`, `modules/remote_start/README.md`, `README.md`, `docs/operations.md`,
  `envs/prod/README.md`). La crea el orquestador solo si el usuario lo pide.
- Issue de seguimiento opcional: trap de reenvío al grupo en `agent-host-pipeline --user` (Parte D).
