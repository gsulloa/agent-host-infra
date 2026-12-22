# Issue #39: el paso nvm nunca se completa porque `NVM_COMMIT` fija el SHA del tag anotado

## Handoff y estado

- Issue: https://github.com/gsulloa/agent-host-infra/issues/39 — "El paso nvm del setup nunca se
  completa: NVM_COMMIT fija el SHA del tag anotado". Causa raíz verificada en el cuerpo.
- Plan: `.claude/plans/39-nvm-commit-pin.md`.
- Rama: `fix/39-nvm-commit-pin` (worktree `agent-host-39`), creada desde `origin/main` en `29fbc4f`.
- Base: `main`. PR: pendiente.
- Rol: planner. Etapa G1, ronda 0. Modelo: Claude `opus`. Coder previsto: Claude `sonnet`;
  reviewer: Claude `opus` (MODELS.md, harness Claude Code).
- Resultados previos: ninguno en esta issue. Plan relacionado: 7 (setup interactivo, origen del pin).
- Este plan no autoriza desplegar, publicar bundle, ejecutar Terraform ni operar AWS. Ningún archivo
  nuevo o modificado debe contener rutas locales absolutas, perfiles AWS reales ni emails.

## Verificación de la causa raíz (hecha por el planner, solo lectura)

```
$ git ls-remote https://github.com/nvm-sh/nvm.git 'refs/tags/v0.42.0*'
d849570131111dc1c5bc7aac5f7c1fb4de8fbe86	refs/tags/v0.42.0       <- objeto tag anotado
2c3c81460220c3164d991cfcd68f130dc85e25e2	refs/tags/v0.42.0^{}    <- commit (pelado)
```

- `host/versions.env:28` fija `d849570…` (tag). `setup_nvm` (`host/core/lib/setup.sh:221`) compara con
  `git -C ~/.nvm rev-parse HEAD`, que siempre devuelve un commit (`2c3c814…`). Nunca coincide.
- El fake `tests/fixtures/setup/tool:40` devuelve por defecto el mismo `d849570…` ante cualquier
  `rev-parse`, y `tests/core/setup.bats` repite ese literal 7 veces, por eso nada falló.

## Resumen de decisiones

| Punto | Decisión |
| --- | --- |
| 1. Pin | `NVM_COMMIT=2c3c81460220c3164d991cfcd68f130dc85e25e2`. Los tests dejan de repetir el literal y usan `$NVM_COMMIT` de `versions.env` (ya exportado en `setup()`), así un pin erróneo en `versions.env` rompe los tests. |
| 2. Verificación | `git -C "$home/.nvm" rev-parse --verify --quiet 'HEAD^{commit}'`. Comentario en `versions.env` que exige el commit pelado (`^{}`) y cómo obtenerlo. Se deja explícito que `HEAD^{commit}` es endurecimiento/documentación: en un repo real `HEAD` ya es un commit; la corrección efectiva es el pin. |
| 3. Test de regresión | El git falso modela el repo real de nvm: `HEAD`, `HEAD^{commit}`, `v0.42.0^{}` y `v0.42.0^{commit}` resuelven al commit `2c3c814…`; `v0.42.0` resuelve al objeto tag `d849570…`; cualquier otra revisión sale con 128. Nuevo test: pasar el SHA del tag a `setup_nvm` falla con "nvm ajeno o de otro pin" y conserva `~/.nvm`; el pin de `versions.env` pasa sobre ese mismo `~/.nvm` sin reclonar. Más invariantes estáticos. |
| 4. Otros pines | Revisados: `NVM_COMMIT` es el **único** pin de objeto Git del repo. El resto son versiones semver/npm (`CLAUDE_CODE_VERSION`, `CODEX_VERSION`, `OPENSPEC_VERSION`, `GH_VERSION`, `PASEO_DEFAULT_VERSION`, `NODE_*`, `PROJECT_NODE_VERSION`), una versión Debian (`GIT_PACKAGE_VERSION`, comparada con `debpin`) y un repo sin SHA (`AGENTS_PIPELINE_REPO`, sigue tags `v*` propios en `pipeline.sh`, sin `rev-parse` contra un pin). Búsqueda de SHAs de 40 hex fuera de `.git`: solo `versions.env`, `tests/core/setup.bats`, el fake y el plan histórico 7. Sin cambios adicionales. |
| 5. Código de salida | **Sin cambios.** Se conserva 0/1/2/130 (ver argumentos abajo). No se toca `setup_step`, `setup_summary`, el protocolo `setup-result-v2` ni `bin/agent-host`. |

### Punto 5: argumentos

1. **"Falló" ya no existe como estado final de un paso.** `setup_step` reintenta en bucle mientras la
   acción falla ("Paso pendiente; puede reintentar u omitir.") y solo sale con 0 (ok), 2 (el usuario
   eligió `s`/Enter) o 130 (`q`/EOF). Todo paso no completado termina como "omitido por el usuario",
   haya fallado antes o no. Distinguir "omitido" de "falló" exigiría estado nuevo (p. ej. recordar si
   hubo un intento fallido) sin cambiar lo que el operador tiene que hacer: reintentar `make setup`.
2. **Contrato documentado y probado.** `docs/operations.md` ya define: 0 completo, 2 completado con
   pasos pendientes/omitidos o deadline, 1 fallo de preflight/sesión, 130 interrupción; y explica que
   `make` envuelve cualquier receta fallida como `Error 2` y que para scripts se use
   `./bin/agent-host setup`. Los tests (`assistant summary supports skip…` espera 2, la publicación del
   resultado recorre 0/1/2/130) lo fijan.
3. **Devolver 0 con pendientes sería inseguro**: ocultaría que faltan logins o Node de proyectos, y
   rompería la semántica de "Completo." del resumen (que también cuenta pendientes no ligados a pasos:
   conflicto del servicio, preparación root, sesiones `other`).
4. **Un código nuevo requiere protocolo v3**: el enum está en allowlists del supervisor
   (`setup_result_publish`/`setup_result_take`) y del CLI local (`cmd_setup`), con detección de
   capacidad `setup-v2`. Cambiarlo introduce desfase CLI/bundle (el CLI rechazaría el resultado como
   "missing or invalid") a cambio de nada accionable.
5. **El síntoma real era el bug de nvm**: hacía que el pendiente fuera permanente. Corregido el pin,
   un setup completo devuelve 0 y `make` no muestra error.

Conclusión: opción más simple y segura = mantener el comportamiento. Si el usuario quisiera ocultar el
`Error 2` de `make` cuando solo hay omisiones deliberadas, sería una issue aparte (requiere decidir
semántica y protocolo); no bloquea esta.

## Alcance

- Corregir el pin `NVM_COMMIT` y documentarlo en `host/versions.env`.
- Endurecer la comparación en `setup_nvm` con `rev-parse --verify --quiet 'HEAD^{commit}'`.
- Fake de git que distingue objeto tag y commit; tests que leen el pin de `versions.env`; test de
  regresión e invariantes estáticos.
- Una línea en `docs/operations.md` (paso 2 del setup) indicando que se verifica el commit de `v0.42.0`.

## Exclusiones

- Cambios de códigos de salida, del protocolo de resultado, de `setup_step`/`setup_summary` o de
  `bin/agent-host` (punto 5).
- Cambiar la versión de nvm (`NVM_VERSION` sigue `v0.42.0`) o `PROJECT_NODE_VERSION`.
- Editar planes históricos (`.claude/plans/7-interactive-host-setup.md` conserva el SHA viejo como
  registro; no se reescribe historia de planes).
- Terraform, IAM, SG, SSM, S3, módulos, lambdas: ninguno se toca.
- Desplegar/publicar el bundle o tocar el host: fuera del pipeline (solo con solicitud explícita).
- Verificación de firma/GPG del tag de nvm (no existe hoy; sería otra issue).

## Archivos

| Archivo | Cambio |
| --- | --- |
| `host/versions.env` | `NVM_COMMIT` al commit pelado + comentario. |
| `host/core/lib/setup.sh` | Línea 221: `rev-parse --verify --quiet 'HEAD^{commit}'`. |
| `tests/fixtures/setup/tool` | Rama `rev-parse` del fake git modela tag vs commit. |
| `tests/core/setup.bats` | Literales `d849570…` → `"$NVM_COMMIT"`; nuevo test de regresión. |
| `tests/static/repo-invariants.bats` | Nuevo `@test` de invariantes del pin nvm. |
| `docs/operations.md` | Una frase en el paso 2 (opcional pero recomendado). |

## Pasos

### 1. `host/versions.env`

Reemplazar las líneas 26-28 por (comentarios en inglés, como el resto del archivo):

```
# Personal projects: independent from system Node and global agent CLIs.
# NVM_COMMIT must be the peeled commit of NVM_VERSION, not the annotated tag
# object: use the `refs/tags/<version>^{}` line of
#   git ls-remote https://github.com/nvm-sh/nvm.git 'refs/tags/<version>*'
# setup_nvm compares it with `git rev-parse HEAD^{commit}` of ~/.nvm.
NVM_VERSION=v0.42.0
NVM_COMMIT=2c3c81460220c3164d991cfcd68f130dc85e25e2
```

`PROJECT_NODE_VERSION` y `GIT_PACKAGE_VERSION` quedan igual.

### 2. `host/core/lib/setup.sh` (`setup_nvm`, línea 221)

Cambiar solo la revisión consultada:

```bash
	[[ "$(git -C "$home/.nvm" rev-parse --verify --quiet 'HEAD^{commit}')" == "$commit" ]] || {
		printf 'nvm ajeno o de otro pin; conservado.\n'; return 1
	}
```

- `--verify --quiet`: imprime solo el SHA o nada (salida no 0); vacío nunca iguala a un SHA validado
  por la regex de la línea 208, así que falla cerrado.
- No cambiar mensaje, orden de comprobaciones, ni el resto de la función. Comillas simples alrededor
  de `HEAD^{commit}` para legibilidad y shellcheck.

### 3. `tests/fixtures/setup/tool` (rama `rev-parse` del git falso)

Reemplazar las líneas 39-40 por una resolución explícita. Definir junto a `name = …` (o justo antes del
bloque `if name == 'git':`) dos constantes con comentario:

```python
# Real nvm v0.42.0 objects: the annotated tag object and the commit it peels to.
NVM_TAG_OBJECT = 'd849570131111dc1c5bc7aac5f7c1fb4de8fbe86'
NVM_TAG_COMMIT = '2c3c81460220c3164d991cfcd68f130dc85e25e2'
```

y en la rama git:

```python
    if 'rev-parse' in args:
        rev = args[-1]
        if rev in ('HEAD', 'HEAD^{commit}', 'HEAD^{}'):
            # A checkout's HEAD always resolves to a commit, never to a tag object.
            print(os.environ.get('SETUP_NVM_COMMIT', NVM_TAG_COMMIT))
        elif rev in ('v0.42.0^{}', 'v0.42.0^{commit}'):
            print(NVM_TAG_COMMIT)
        elif rev == 'v0.42.0':
            print(NVM_TAG_OBJECT)
        else:
            sys.exit(128)
```

- `SETUP_NVM_COMMIT` sigue permitiendo simular un clon ajeno (test existente con `000…0`).
- Cualquier `rev-parse` inesperado sale 128 (falla cerrado; no imprime nada).
- Confirmar con `grep` que en `tests/core/setup.bats` no hay otros usos de `rev-parse` vía este fake
  (hoy no los hay; `setup_identity` usa `git config`, que pasa al git real).

### 4. `tests/core/setup.bats`

a) Sustituir los 7 literales `d849570131111dc1c5bc7aac5f7c1fb4de8fbe86` (líneas ~92, 96, 106, 111, 115,
119) por `"$NVM_COMMIT"` dentro de los `bash -c '…'` (la variable ya está exportada en `setup()` desde
`host/versions.env`; las comillas simples externas hacen que la expanda el bash hijo). Igual con
`v0.42.0` → `"$NVM_VERSION"` y `22.16.0` → `"$PROJECT_NODE_VERSION"` solo en las llamadas a
`setup_nvm` (las aserciones de ruta `v22.16.0` pueden quedar o usar la variable; mantener coherencia).
El test con `SETUP_NVM_COMMIT=000…0` no cambia de sentido.

b) Nuevo test, ubicado tras "nvm refuses npm prefix mismatched pins…":

```bash
@test "nvm pin is the peeled commit: an annotated tag SHA is refused and an existing clone is kept" {
 # Real v0.42.0 objects (see tests/fixtures/setup/tool). Regression for #39.
 local tag_object=d849570131111dc1c5bc7aac5f7c1fb4de8fbe86
 [ "$NVM_COMMIT" != "$tag_object" ]
 [ "$(git -C "$HOME" rev-parse 'v0.42.0^{}')" = "$NVM_COMMIT" ]
 run bash -c 'source "$SETUP_LIB"; setup_nvm "$HOME" "$NVM_VERSION" d849570131111dc1c5bc7aac5f7c1fb4de8fbe86 "$PROJECT_NODE_VERSION"'
 [ "$status" -eq 1 ]
 [[ "$output" == *'nvm ajeno o de otro pin; conservado.'* ]]
 [ -f "$HOME/.nvm/nvm.sh" ]
 [ ! -e "$SETUP_NVM_CALLS" ]
 # Same ~/.nvm (as on the deployed host) completes with the pin, without recloning.
 run bash -c 'source "$SETUP_LIB"; setup_nvm "$HOME" "$NVM_VERSION" "$NVM_COMMIT" "$PROJECT_NODE_VERSION"'
 [ "$status" -eq 0 ]
 [ -x "$HOME/.nvm/versions/node/v$PROJECT_NODE_VERSION/bin/node" ]
 [ "$(jq -s '[.[] | select(.tool=="git" and (.args | index("clone")) != null)] | length' "$SETUP_TOOL_CALLS")" -eq 1 ]
 jq -es --arg nvm "$HOME/.nvm" 'map(select(.tool=="git" and .args[0]=="-C" and .args[1]==$nvm and (.args | index("rev-parse")) != null)) | length > 0 and all(.args[-1] == "HEAD^{commit}")' "$SETUP_TOOL_CALLS"
}
```

Notas para el coder:
- La línea `git -C "$HOME" rev-parse 'v0.42.0^{}'` usa el fake (primero en `PATH`) y comprueba que
  fake y `versions.env` coinciden en el commit. El último `jq` filtra solo las llamadas
  `git -C ~/.nvm rev-parse …` (excluye esa comprobación) y debe fallar si `setup_nvm` vuelve a
  `rev-parse HEAD` sin `^{commit}`. Esa última línea va en el commit 2 (ver orden de commits).
- El primer `setup_nvm` clona (fake) y luego rechaza; el `~/.nvm` queda (nunca se borra). Si el
  orden real de comprobaciones hace que `SETUP_NVM_CALLS` exista antes del rechazo, ajustar la
  aserción a "no contiene `install`", sin cambiar código de producción.

c) Prueba de sensibilidad (no se commitea): con `NVM_COMMIT` revertido localmente a `d849570…` en
`versions.env`, deben fallar al menos "pinned nvm is idempotent…", el nuevo test y "full personal flow
completes…". Restaurar el valor correcto antes de commitear. Reportar el resultado en el informe del
coder.

### 5. `tests/static/repo-invariants.bats`

Nuevo `@test` (estilo del archivo, tab):

```bash
@test "nvm pin is a peeled commit compared with HEAD^{commit}" {
	grep -Eq '^NVM_COMMIT=[a-f0-9]{40}$' host/versions.env
	# v0.42.0 annotated tag object (issue #39); the pin must be its ^{} commit.
	! grep -q '^NVM_COMMIT=d849570131111dc1c5bc7aac5f7c1fb4de8fbe86$' host/versions.env
	grep -Fq "rev-parse --verify --quiet 'HEAD^{commit}'" host/core/lib/setup.sh
	grep -Fq 'refs/tags/<version>^{}' host/versions.env
}
```

### 6. `docs/operations.md` (paso 2 del setup, línea ~534)

Cambiar "Install pinned nvm and project Node under `~/.nvm`." por algo como "Install pinned nvm
(the commit that `v0.42.0` peels to, verified with `HEAD^{commit}`) and project Node under `~/.nvm`."
Sin más cambios de documentación (el contrato de códigos de salida ya está documentado).

## Orden de commits

Mensajes en inglés; atribución según indique el orquestador (remote personal `gsulloa`).

1. `fix: pin nvm to the peeled v0.42.0 commit instead of the tag object` — `host/versions.env`
   (pin + comentario), `tests/fixtures/setup/tool`, `tests/core/setup.bats` (literales → variables y
   test de regresión **sin** la última línea `jq` de `^{commit}`). Verde por sí solo: el fake
   resuelve `HEAD` y `HEAD^{commit}` al mismo commit.
2. `fix: verify the nvm checkout with rev-parse HEAD^{commit}` — `host/core/lib/setup.sh`, la línea
   `jq` de `^{commit}` en el test, `tests/static/repo-invariants.bats`, `docs/operations.md`.

Cada commit con `make check` verde; al final `make check-strict` verde.

## Criterios de aceptación

- [ ] `host/versions.env` fija `NVM_COMMIT=2c3c81460220c3164d991cfcd68f130dc85e25e2` con el
      comentario sobre `^{}`.
- [ ] `setup_nvm` compara con `rev-parse --verify --quiet 'HEAD^{commit}'`; nada más cambia en la
      función.
- [ ] El git falso devuelve el objeto tag para `v0.42.0` y el commit para `HEAD`/`^{}`/`^{commit}`.
- [ ] Ningún test repite el SHA como pin; usan `$NVM_COMMIT` de `versions.env`.
- [ ] El test nuevo falla si se pasa/fija el SHA del tag anotado y prueba que un `~/.nvm` existente
      se conserva y completa sin reclonar.
- [ ] Prueba de sensibilidad del paso 4c reportada.
- [ ] Sin cambios en códigos de salida, protocolo de resultado, Terraform, IAM, SG ni secretos.
- [ ] `make check-strict` verde sobre el HEAD final.
- [ ] (Post-merge, fuera del pipeline y solo con despliegue autorizado) el paso nvm se completa en el
      host con el `~/.nvm` existente.

## Pruebas

- `make check` tras cada commit; `make check-strict` al final (bats, shellcheck, shfmt, etc.).
- Focalizadas: `bats tests/core/setup.bats`, `bats tests/static/repo-invariants.bats`.
- Prueba de sensibilidad local (paso 4c), sin commitear.
- Sin red en el gate: los SHAs están fijados en el fake; el planner ya los verificó con `ls-remote`.
  El reviewer puede repetir `git ls-remote` (lectura pública, sin credenciales) si lo desea.

## Impacto en el host

- El `~/.nvm` actual fue clonado por el propio setup con `--branch v0.42.0 --depth 1`, así que su
  `HEAD` es `2c3c814…`. Con el bundle nuevo, `setup_nvm` no reclona (`~/.nvm` existe), pasa la
  comparación, verifica árbol limpio, carga `nvm.sh --no-use`, instala Node `22.16.0` si falta (descarga
  desde nodejs.org a `~/.nvm/versions`, en el volumen persistente) y agrega los bloques de perfil
  idempotentes. **No se borra nada.**
- Si el operador hubiera modificado `~/.nvm` (árbol sucio) o tuviera otro commit, el paso sigue
  pendiente con el mismo mensaje y conserva el directorio: comportamiento intencional sin cambios.
- Activación: requiere publicar el bundle nuevo y reprovisionar (`versions.env` se copia a
  `/etc/agent-host/versions.env`), lo que implica `terraform apply` del objeto S3 del bundle y su
  parámetro SSM `bundle_key` (reemplazo del objeto por clave sha256, ya previsto en `bundle.tf`).
  Solo con solicitud explícita del usuario, perfil/cuenta verificados y plan revisado; fuera de este
  pipeline. Después: `make setup` y elegir `e` en el paso nvm.

## IAM / SG / secretos (blast radius)

- IAM: sin cambios. SG: sin cambios (sin ingress). Secretos: ninguno; los SHAs son públicos.
- El clon de nvm sigue restringido a HTTPS, sin hooks ni plantillas, y la identidad verificada pasa a
  ser la correcta: la verificación del commit fijado vuelve a proteger realmente el `source nvm.sh`
  (hoy, como siempre falla, el código de nvm nunca se ejecutaba; tras el fix se ejecuta solo si el
  commit coincide con el pin auditado).
- No se modifica ningún control de seguridad para que un test pase: el cambio corrige el dato del pin
  y endurece (no relaja) la comparación.

## Costos y apagado

- Costo AWS: ninguno nuevo. Sin recursos, sin NAT/EIP, sin cambios en idle shutdown.
- Al desplegar (fuera del pipeline): un objeto S3 de bundle nuevo de pocos KB y la actualización del
  parámetro SSM, costo despreciable. La instalación de Node usa unos ~100 MB del volumen persistente ya
  existente; transferencia de entrada sin costo.
- Apagado: sin cambios. `make setup` ya mantiene su propio lease acotado a 60 minutos.

## Riesgos

- Bajo. Si el upstream moviera el tag `v0.42.0` (improbable), un clon nuevo fallaría la verificación y
  quedaría pendiente sin ejecutar código ajeno: falla cerrado, que es lo deseado.
