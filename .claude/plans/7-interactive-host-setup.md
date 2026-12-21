# Issue #7: asistente interactivo del host

## Handoff y estado

- Issue: https://github.com/gsulloa/agent-host-infra/issues/7 — `feat: asistente interactivo para preparar y autenticar el host de agentes`. Texto completo leído con `gh issue view 7 --repo gsulloa/agent-host-infra`; copia del orquestador: `/tmp/agent-host-issue-7.json`.
- Plan: `.claude/plans/7-interactive-host-setup.md`.
- Rama: `feat/7-interactive-host-setup`.
- Base: `main`, `origin/main` inicial `bc9ee82050221d08745f6159dad5203ec48ae9f7`.
- PR: pendiente.
- Rol: planner nativo Codex. Modelo efectivo: `gpt-6.1-sol`, razonamiento high. Etapa G1, ronda 0.
- Resultados previos: issue creada y diseño aprobado por el usuario; worktree nuevo limpio desde main. El trabajo de despliegue existente en el worktree `sassy-squid` es ajeno y debe preservarse sin copiarlo ni incorporarlo.
- Estado: PLAN: READY. Este documento autoriza implementación dentro del pipeline; no implica autorización para desplegar ni realizar logins por el usuario. Máximo una ronda posterior de fix/re-verificación según PIPELINE.md.

## Alcance y exclusiones

Añadir `AWS_PROFILE=GulloaAdmin make setup` y `./bin/agent-host setup` como asistente local que reutiliza el arranque existente, espera SSM/salud y abre una sesión SSM con TTY real. En el host prepara herramientas y guía la configuración personal como `agent`, con `HOME=/home/agent` en el volumen persistente cifrado. Debe ser repetible: conservar instalaciones compatibles, configuraciones, repos y autenticaciones válidas; ofrecer omitir, reintentar o terminar; resumir los pendientes.

Incluye Git, nvm y un Node de proyectos fijado; comprobación/reparación explícita de los CLIs mediante sus instaladores existentes; identidad Git; GitHub por HTTPS con su credential helper; login de Codex con ChatGPT y de Claude con suscripción; clonado opcional bajo `/home/agent/worktrees`; hold propio acotado y documentación/pruebas con mocks.

Quedan fuera: recursos o políticas Terraform, ingress/egress, claves SSH, otro transporte, nuevos servicios, upgrades generales, pairing automático, gestión del perfil AWS global, copiar credenciales locales, migrar/borrar sesiones ajenas, reescribir secretos SSM, reparar el primer despliegue, AWS real, inferencias de pago y logins desatendidos. El setup no ejecuta proyectos, hooks, instalaciones npm de repos clonados ni submódulos. No modificar cloud-init para solicitar autenticación. No crear issue/PR/commit desde planner ni actualizar bitácora: esta etapa no crea issue ni PR.

## Evidencia del repositorio y decisiones

1. `bin/agent-host` ya tiene `cmd_start`, polling SSM/salud y `AWS-StartInteractiveCommand` en `connect`; reutilizar esas piezas. `ssm_run` captura salida de Run Command: queda limitado a comprobaciones no sensibles, nunca a logins, identidad Git, URLs de repos o códigos. Los prompts personales se ejecutan solamente en el host dentro de la sesión interactiva.
2. `host/versions.env` fija Node del sistema `22.16.0`, Codex `0.173.0`, Claude Code `2.1.335` y gh `2.105.0`; los instaladores de `host/agents/` ya son idempotentes. El setup no instala CLIs con el npm de nvm ni toca NodeSource, el servicio o el runtime para cambiar el Node de proyectos.
3. El watcher no considera las sesiones de shell como actividad. Su `hold-until` actual es del usuario y max uptime prevalece sobre hold. Añadir una lease propia en `/run`, independiente de ese archivo y del tag `IdleShutdown`; no guardar/restaurar una copia de hold-until porque perdería cambios concurrentes del usuario.
4. El bundle incluye automáticamente los nuevos scripts bajo `host/`. El setup exige una versión publicada/provisionada que los contenga; si falta el entrypoint remoto, informar cómo publicarlo/provisionarlo en una operación autorizada. No subir scripts locales ni desplegar automáticamente para ocultar esa ausencia.
5. El servicio tiene HOME persistente e instala los CLIs globalmente. Cargar nvm con `--no-use` en shells personales permite elegir Node por proyecto sin modificar el entorno de systemd ni el PATH de las operaciones administrativas del setup.

## Flujos oficiales y compatibilidad

Las fuentes fueron consultadas el 2026-12-21. Las versiones fijadas y su `--help`/comportamiento real son la autoridad durante implementación; no trasladar a ellas flags nuevos solo porque aparecen en documentación actual. Si un comando necesario no está disponible, marcar pendiente con versión requerida o ajustar un pin explícito y justificarlo en la PR; no instalar `latest` silenciosamente.

- **Codex:** consultar `codex login status` sin imprimir su salida cruda; clasificar autenticación de ChatGPT, otro método o sesión ausente. Lanzar `codex login --device-auth` en TTY; el usuario abre el enlace y aprueba el código en su navegador. Device code requiere habilitación de la cuenta/workspace; si está bloqueado, ofrecer reintento/omisión e indicar el ajuste humano. No copiar `auth.json`, recurrir a API keys o abrir un túnel adicional. La documentación también advierte un log específico de login; dirigir los diagnósticos soportados a un directorio privado temporal en tmpfs y limpiarlo, preservando el caché OAuth bajo HOME. Verificar los controles disponibles en `0.173.0`, incluido `log_dir`, antes de fijar la invocación. [OpenAI Docs: autenticación CLI](https://learn.chatgpt.com/docs/auth?surface=cli).
- **Claude:** `claude auth status` devuelve JSON y estado de salida; clasificar `claude.ai` sin imprimir el documento completo ni confundir una API key con suscripción. `claude auth login`, sin `--console`, guía la suscripción y permite completar URL/código manual cuando el navegador remoto no abre. No usar `setup-token`, modo `-p`, scraping OAuth ni un supuesto flag `--device-auth`. Confirmar capacidades con la versión `2.1.335`; no iniciar una conversación/inferencia para probar auth. [Autenticación](https://code.claude.com/docs/en/authentication), [referencia CLI](https://code.claude.com/docs/en/cli-reference).
- **GitHub:** `gh auth status --hostname github.com` capturado y reducido a estado; login interactivo `gh auth login --hostname github.com --git-protocol https --web`, sin clipboard, PAT por stdin ni generación/subida de claves SSH. El navegador se usa en el equipo del usuario mediante la URL/código que muestre gh. Tras éxito, y con autorización del paso, `gh auth setup-git --hostname github.com`; limitar cambios a ese host y conservar helpers de otros hosts. En Linux sin keyring gh puede persistir su caché en archivo: mantenerlo privado bajo `/home/agent` cifrado y explicarlo; no forzar `--insecure-storage`. [Login](https://cli.github.com/manual/gh_auth_login), [credential helper](https://cli.github.com/manual/gh_auth_setup-git).
- **nvm:** fijar `v0.42.0` y el commit resuelto `d849570131111dc1c5bc7aac5f7c1fb4de8fbe86` en los datos controlados de instalación; validar la descarga contra la identidad fijada. Instalar por usuario en `/home/agent/.nvm`, sin sudo dentro de nvm, sin cambios automáticos del instalador a perfiles (`PROFILE=/dev/null`). Incorporar un bloque administrado pequeño que cargue `nvm.sh --no-use` en los perfiles Bash pertinentes; conservar el contenido ajeno, detectar enlaces/conflictos y no duplicar bloques. Fijar `PROJECT_NODE_VERSION=22.16.0` independientemente de `NODE_VERSION` del sistema; instalar/reusar esa versión y explicar `nvm use`/`.nvmrc`. No sustituir aliases/defaults existentes ni ejecutar una `.nvmrc` como shell. [README oficial fijado](https://github.com/nvm-sh/nvm/blob/v0.42.0/README.md).

No afirmar validación remota de estos flujos con pruebas mock. La elegibilidad de las suscripciones y políticas de organización se verifica en la sesión humana.

## Seguridad de la sesión y secretos

`AWS-StartInteractiveCommand` da TTY, pero Session Manager puede grabar entrada/salida según documento, preferencias y configuración del agente. Antes de cualquier entrada personal/login, leer el documento efectivo de sesión y las preferencias `SSM-SessionManagerRunShell` mediante `ssm:GetDocument`, y comprobar en el host los ajustes efectivos de Session Manager que habilitan logging a disco. La implementación debe contrastar el esquema real del agente instalado y sus defaults, sin buscar/imprimir archivos de autenticación. Extraer exclusivamente un resultado seguro: permitido, logging habilitado o verificación imposible.

El caso default esperado es comprobable: documento AWS conocido, preferencias ausentes con error tipado `InvalidDocument` o preferencias válidas sin destinos, y ajustes del agente ausentes/default sin captura a disco. No tratar AccessDenied, red, JSON inválido, documento desconocido, shell profile con grabación, destinos S3/CloudWatch o configuración no comprendida como ausencia de logging. En cualquiera de esos casos detenerse antes de prompts/login y explicar el requisito pendiente. No modificar documentos, preferencias ni logging global, ni ofrecer un flag de bypass. La cuenta real no se ha consultado en G1: su verificación sigue pendiente de ejecución autorizada. [Limitaciones oficiales de logging SSM](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-logging.html).

No usar `set -x`, `tee`, `script`, transcripciones, redirección de login a archivos persistentes, depuración HTTP ni logging de argv que contengan entradas personales. Desactivar tracing heredado antes de cualquier dato sensible. Los prompts y procesos de login usan directamente los descriptores de la TTY; no pasan por `ssm_run`, pipelines o command substitution. Las consultas de status se capturan solo para producir booleanos/clasificaciones y no se vuelcan crudas. No llamar `gh auth token`, leer/imprimir `auth.json` ni extraer tokens OAuth.

La configuración personal y los cachés normales de los CLIs se conservan bajo `/home/agent`, propiedad de `agent`, con umask 077 para nuevas credenciales/directorios privados y sin chmod/chown recursivo sobre datos existentes. Los logs de diagnóstico que el CLI no permita desactivar deben ir a un directorio temporal privado de tmpfs por ejecución; no cambiar su caché persistente ni sobrescribir configuraciones administradas. Limpiar solo ese directorio en salidas y señales. Si la versión no permite evitar diagnósticos persistentes potencialmente sensibles, marcar ese login pendiente, sin afirmar garantías inexistentes. La documentación distinguirá caché OAuth persistente, diagnóstico temporal, terminal del usuario y posibles logs de terceros; no prometer ausencia universal de registros.

Lanzar el ayudante personal con entorno limpio: `HOME`, `USER`, `LOGNAME`, `SHELL`, `TERM` validado y PATH del sistema explícitos; quitar `BASH_ENV`, `ENV`, overrides de home/config externos y variables de tokens/proveedores heredadas. No cargar `/run/agent-host/secrets.env` ni el entorno AWS local en el login. Si el servicio conserva credenciales API/SSM previas que prevalezcan sobre OAuth, reportar el conflicto y la acción humana pendiente sin imprimir valores ni borrarlas. No declarar que ese servicio ya usa la suscripción solamente por haber completado un login interactivo.

## Archivos previstos

| Archivo | Cambio previsto |
| --- | --- |
| `Makefile` | Añadir target/phony `setup`, sin interpolar entradas personales en recetas o ARGS. |
| `bin/agent-host` | Uso y despacho setup; preflight TTY/herramientas/config; reutilización del arranque; lectura segura de documentos SSM; start-session con comando fijo y retorno de errores. |
| `host/core/bin/agent-host-setup` (nuevo) | Supervisor privilegiado de alcance fijo: validaciones, preparación de herramientas, lease temporal, entorno limpio, cambio a agent y limpieza. |
| `host/core/bin/agent-host-setup-user` (nuevo) | Asistente personal en TTY: etapas, Git/nvm, auth, repos, reintento/skip y resumen. |
| `host/core/lib/setup.sh` (nuevo, si facilita pruebas) | Funciones pequeñas de validación/estado sin acciones al source; sin bypass de comprobaciones de producción. |
| `host/versions.env` | Pins separados de nvm/Node de proyectos y paquete Git para Ubuntu 24.04; no cambiar los pins existentes sin necesidad demostrada. |
| `host/agents/git/install.sh` (nuevo) | Instalación/consulta idempotente de Git del repositorio oficial Ubuntu con versión de paquete controlada. |
| `host/agents/{codex,claude-code,gh}/install.sh` | Solo ajustes mínimos si son necesarios para reutilizarlos con PATH/Node del sistema; no añadir login. |
| `host/core/bin/agent-host-idle-check` | Leer leases setup válidas además del hold existente; conservar precedencia de pin/max uptime y resto de señales. |
| `tests/cli/setup.bats`, `tests/core/setup.bats` (nuevos) | Cobertura de orquestación local, asistente remoto y seguridad mediante mocks. |
| `tests/core/idle-check.bats` | Lease activa/vencida, limpieza, max uptime y preservación de holds/pins. |
| `tests/fixtures/setup/` (nuevo) | CLIs y transporte falsos, expectativas de argv y PTY con Python estándar; ningún dato real. |
| `README.md`, `docs/operations.md`, `host/agents/README.md`, `tests/README.md` | Primer uso, reanudación, sesiones, Node, logging, costo/apagado y límites de pruebas. |

No se prevén cambios a `modules/`, `envs/`, `bootstrap/`, IAM, red o runtime adapters. Mantener el contrato de capas: no introducir nombres de runtimes en `bin/`, `host/core/` ni `host/agents/`. Los nuevos entrypoints deben ser ejecutables y tener shebang; el gate ya descubre scripts y tests nuevos.

## Pasos de implementación

1. **Preflight local y transporte.** Comprobar stdin/stdout/stderr TTY antes de empezar AWS; errores claros para `aws`, `session-manager-plugin`, `jq` y configuración/INSTANCE_ID. Preservar el perfil AWS explícito heredado sin cambiar config global. Reusar `cmd_start` y los timeouts validados existentes. Comprobar documentos de sesión/logging sin valores sensibles; iniciar `AWS-StartInteractiveCommand` con un comando literal hacia el supervisor root. Serializar parámetros como JSON válido y no insertar respuestas del usuario en comandos. Propagar fallos de arranque, salud, sesión y cancelación.
2. **Supervisor y precondiciones remotas.** Confirmar TTY, usuario agent, HOME y montaje persistente esperado con los mecanismos existentes de identidad del montaje; no crear un home de emergencia en root ni formatear/remontar. Comprobar versión/entrypoint del bundle y logging del agente. Usar PATH confiable del sistema, no shells de login/perfiles para root. Crear lock exclusivo de setup independiente del lock del watcher; un segundo setup concurrente informa ocupado. Instalar/verificar Git y los CLIs ofrecidos usando instaladores oficiales ya existentes, como root y con npm/Node del sistema. Conservar versiones válidas; pedir antes de reparaciones/actualizaciones que alteren una instalación personal ajena. No llamar al provisioner completo, reiniciar servicios ni materializar secretos como efecto de setup.
3. **Pins y herramientas personales.** Resolver antes del commit la versión exacta del paquete Git de Ubuntu 24.04/arquitecturas soportadas y registrarla en `versions.env`; instalar explícitamente ese paquete (incluidas dependencias Git necesarias), sin selección dinámica de `latest`. Si el pin no está disponible o ya hay una instalación ajena incompatible, fallar el paso con diagnóstico y opción de omitir, sin downgrade silencioso. Instalar/reusar nvm y Node de proyectos como agent; validar el pin/descarga y no reemplazar un directorio `.nvm` ajeno/conflictivo. Detectar `prefix` incompatible de `.npmrc` y dejarlo pendiente en vez de borrarlo. No modificar perfiles fuera del HOME ni seguir symlinks que escapen a él. Probar shells Bash nuevos interactivos/de login, con loader `--no-use`; los procesos systemd/CLIs del setup mantienen Node del sistema incluso después de usar otro Node en un shell de proyecto.
4. **Identidad, estados y reanudación.** Ejecutar el script personal con `runuser`/equivalente que conserve los FDs TTY, uid/gid de agent, HOME correcto y cwd bajo HOME; usar Bash sin perfiles para el propio asistente. Verificar estas condiciones otra vez en el entrypoint personal. Usar `read -r` y arrays/argumentos citados; sin eval, `bash -c` con entrada, source de datos o expansión aritmética no validada. Leer el nombre/email Git actual, ofrecer conservar por defecto y pedir reemplazo explícito. Rechazar caracteres de control; escribir mediante `git config --global` como agent preservando claves ajenas. Consultar instalaciones/config/sesiones en cada ejecución: no mantener un marcador de “auth completa” como autoridad. Para cada paso ofrecer ejecutar/reintentar, omitir o salir; EOF/cancelación termina ordenadamente y deja resumen incompleto, sin bucles infinitos. Solo guardar estado adicional no sensible si aporta algo sobre estas comprobaciones.
5. **Autenticaciones.** Aplicar los flujos oficiales anteriores, con aceptación independiente por proveedor y checks posteriores. Una sesión válida se conserva por defecto; no ejecutar logout para reintentar ni convertir automáticamente un método API existente. Tener versiones/flags conocidos y diagnósticos tmpfs antes del primer login. El resultado depende del CLI y su status posterior, nunca solo de que se haya abierto una URL. Resumir autenticado con suscripción, otro método, omitido, fallido o pendiente, sin direcciones/códigos/tokens del login.
6. **Repos opcionales.** Solicitar `OWNER/REPO` o URL canónica `https://github.com/OWNER/REPO[.git]`; limitar esta entrega a github.com y HTTPS. Validar componentes por allowlist, rechazar controles, `..`, segmentos vacíos, opciones, usuario/contraseña, query/fragment, SSH, `file://`, `ext::` y hosts distintos. Normalizar a URL sin credenciales y destino determinista bajo `/home/agent/worktrees/<owner>/<repo>`. Verificar contención física y symlinks de cada ancestro, y no reutilizar/sobrescribir un destino existente. Usar `git clone -- "$url" "$dest"` como argumentos, con política de protocolos que permita solo HTTPS también ante redirects/rewrites; nunca ejecutar texto del usuario. No pedir tokens, ejecutar código del repo ni instalar dependencias. Un fallo se reporta y reintenta explícitamente; conservar cualquier directorio parcial para inspección, sin borrado automático.
7. **Resumen, docs y gate.** Dar versiones/ubicaciones de herramientas, identidad configurada, estados resumidos de proveedores, repos creados/existentes y acciones pendientes. No incluir material de login. Volver a consultar status sin inferencia pagada ni imprimir datos crudos. Distinguir “completo”, “completado con pendientes”, “fallido/cancelado”; documentar códigos de salida estables (0 completo, 2 pendientes, 1 fallo, 130 interrupción). Explicar reanudación con el mismo `make setup` y el comportamiento al faltar bundle, montaje, policy o permisos. Ejecutar las pruebas nuevas y `make check`; reviewer ejecutará `make check-strict` sobre su HEAD revisado.

## Hold, costo y apagado

El supervisor crea una lease root-owned única en `/run/agent-host/setup-holds/<id>/until`, con id aleatorio seguro, epoch decimal validado y vencimiento máximo de 60 minutos desde el inicio. Escritura atómica y directorios no manipulables por agent. No modifica `/var/lib/agent-host/hold-until`, tags ni excepciones ajenas. El watcher considera las leases válidas como hold solo hasta su deadline, sin ampliar su prioridad: pin existente conserva su semántica y max uptime sigue venciendo el setup.

El supervisor limita también la duración del proceso interactivo a ese máximo, avisa el deadline al comenzar y permite reejecutar tras vencimiento. No hay heartbeat que renueve automáticamente la lease. En éxito, error, EOF, HUP/INT/TERM o desconexión que alcance al proceso, propagar señal/retorno al hijo y limpiar únicamente su directorio/diagnósticos. Un SIGKILL o corte abrupto puede impedir el trap: la lease expira sola y `/run` se vacía al reiniciar. Ignorar leases malformadas, vencidas o con vencimiento fuera del límite; no convertir una entrada corrupta en hold permanente. Probar que la limpieza no borra una lease concurrente/ajena ni un hold/pin cambiado mientras corría setup.

No parar automáticamente la VM al salir: podría haber agentes activos. Liberar la lease devuelve el control al watcher, que puede apagar pronto si ya se alcanzó el idle existente. Explicar que hold no reinicia el contador de actividad y mostrar `make status`/`make down` para operación deliberada. Con pin previo, advertir que seguirá encendida por decisión del usuario; no desactivarlo.

Sin nuevos recursos AWS, NAT, EIP o servicios permanentes. El costo incremental es el tiempo EC2 que setup mantenga la VM encendida, más descargas/almacenamiento de herramientas y repos; para una lease de una hora, el incremento de cómputo atribuible a ella queda acotado aproximadamente a una hora por ejecución al `HOURLY_PRICE` configurado, más la cadencia del watcher y los tiempos de arranque/operación existentes. No es un límite del gasto total de la cuenta: ejecuciones sucesivas, actividad o pin pueden prolongar el uso. EBS/snapshots ya siguen facturando con VM apagada. No cambiar el presupuesto ni usar precios nuevos inventados. No ejecutar inferencias/API como validación.

## IAM, SG y blast radius

- **IAM:** sin cambios a instance profile, Lambda o policies Terraform. Reutilizar permisos de arranque/consulta/SSM del operador para una instancia y documentos conocidos. Documentar la lectura concreta de documentos necesaria; ante AccessDenied, diagnóstico y paso pendiente, sin pedir permisos amplios ni modificar la cuenta. Nunca usar credenciales locales copiadas en el host.
- **SG/red:** cero ingress; HTTPS para GitHub/instaladores y SSM existente. No abrir puerto callback, SSH público ni egress SSH; sin túnel adicional ni nueva clave. No cambiar IMDSv2, cifrado, hardening o prevent_destroy.
- **Privilegios:** la sesión administradora ya permite sudo; el supervisor hace solo preparación fija y lease, y las entradas personales se procesan después de bajar a agent. Validar binarios, HOME y montaje; nunca ejecutar repos o datos del usuario como root. No conceder sudo a agent.
- **Secretos:** cachés OAuth y Git pertenecen a agent en EBS cifrado y pueden quedar incluidos en snapshots existentes: documentar persistencia y acceso/revocación. Ni Terraform/state/tfvars, logs de Run Command, diagnósticos persistentes, resúmenes ni evidencia de PR contendrán tokens, enlaces o códigos. No registrar en bitácora resultados de login.

## Aceptación y pruebas requeridas

| Criterio observable | Prueba local sin AWS/root/login real |
| --- | --- |
| `make setup` llega al CLI correcto y exige TTY antes de AWS. | Bats + PTY real de Python estándar; invocación sin TTY falla y no registra AWS. Verificar dependencia ausente/config inválida. |
| Arranque stopped/running, SSM/salud, timeouts y fallos son correctos. | Fake aws registra argv JSON; estados stopped/running, polling, error/timeout y ausencia de start-session tras fallo. Mantener tests actuales de configuración literal. |
| La sesión usa el comando fijo y personalización como agent/HOME persistente. | Mock de start-session/sudo/runuser con ejecución del ayudante en PTY; comprobar FDs TTY, identidad, HOME/cwd/PATH y entorno sin tokens/BASH_ENV. Rechazar uid/HOME/montaje incorrectos y bundle ausente. No afirmar prueba AWS real. |
| Logging conocido inseguro/desconocido detiene auth; default verificado continúa. | Fixtures de documentos/default ausente tipado, S3/CloudWatch, logging disco, shell profile de grabación, AccessDenied, error red y JSON inválido. Ningún mock de login debe ejecutarse tras rechazo. |
| Instalación repetida conserva versiones/config y Node del sistema. | Fakes apt/dpkg/npm/nvm/CLI: pins y arquitectura, descarga fallida, herramienta ya presente, segunda ejecución sin reinstalar, perfiles no duplicados y contenido ajeno intacto. Simular Node de proyecto distinto y comprobar rutas del Node/npm administrativo y entorno del servicio intactos. |
| Identidad y repos se manejan como datos y no sobrescriben contenido. | Nombres con espacios/comillas/dólares literales; rechazo controles y reemplazo no autorizado. Repos existentes, fallo parcial, symlinks fuera del root y payloads `$()`, backticks, `;`, opciones, traversal, URL con credenciales, SSH/otros protocolos no crean marcadores ni ejecutan comandos. |
| Auth válida se conserva, ausente/fallida se reintenta u omite. | Fakes `gh`, `codex`, `claude` con suscripción/API/expirada/ausente, cancelación, flags no disponibles y device auth bloqueado. Verificar argv, ausencia de logout/setup-token/API/inferencia, helpers restringidos a github.com y status final clasificado. |
| Códigos, URLs y tokens ficticios quedan solo en TTY/cachés permitidos. | Mocks emiten canarios; inspeccionar logs de fake Run Command, archivos creados, resúmenes y diagnósticos después de limpieza: sin canarios fuera de la TTY y cachés privados esperados. Comprobar umask, paths bajo HOME, logs tmpfs y limpieza específica. No usar secretos reales. |
| Hold propio expira/limpia y conserva excepciones. | Reloj fijo: lease activa/vencida/malformada, deadline máximo, timeout, EXIT/INT/TERM/HUP y caída sin trap. Watcher sigue respetando max uptime/pin/hold previo. Un cambio concurrente de hold y una lease ajena sobreviven a la limpieza. |
| Reanudar conserva repos, sesiones y datos; resumen refleja pendientes. | Dos ejecuciones sucesivas con fixtures persistentes, EOF y omisión; status se consulta de nuevo y no se confía en un marcador antiguo. Retornos completo/pendientes/fallo/cancelación documentados. |

Ejecutar Bats de setup/idle y después `make check` completo; exigir `make check-strict` al reviewer sobre el HEAD efectivo, sin omitir herramientas ni relajar controles. No añadir comandos AWS reales a tests. El gate existente cubre Terraform fmt/init sin backend/validate, tflint, Trivy, Checkov, ShellCheck, shfmt, Bats, configuración Codex y gitleaks. Las salidas/evidencias de pruebas usarán exclusivamente credenciales/códigos ficticios.

**Ensayo humano posterior a despliegue explícitamente autorizado, pendiente:** ejecutar make setup con perfil/cuenta verificados; confirmar preflight real de preferencias/agente SSM; uid/TTY/HOME y UUID montado; aprobar cada login desde navegador local sin adjuntar códigos; comprobar uso de suscripción y conflictos de entorno del servicio; repetir conservando sesiones/repos; usar otra versión Node en proyecto y comprobar salud del runtime; cancelar/desconectar para verificar lease; observar expiración/idle sin actividad ni pin y confirmar persistencia tras nuevo arranque. No ejecutar este ensayo desde planner/coder/reviewer ni declararlo aprobado por mocks.

## Validación de G1 y notas para coder

`make check` ejecutado sobre la base de este worktree el 2026-12-21: **verde**, sin herramientas omitidas; 78 tests Bats generales + 10 del adapter, 49 comprobaciones de políticas Codex, Trivy sin findings, Checkov 188 passed/0 failed/14 skips ya existentes y gitleaks sin fugas. Se conserva un aviso existente del provider sobre `data.aws_region.current.name` deprecado; no repararlo como parte de esta issue.

El gate generó caches y tres lockfiles no versionados: `modules/host/.terraform.lock.hcl`, `modules/network/.terraform.lock.hcl`, `modules/remote_start/.terraform.lock.hcl`. No forman parte del alcance ni del plan de commits; el orquestador/coder debe mantenerlos fuera del diff de la issue. Planner no los incorpora ni modifica. Única edición intencional de G1: este plan. Sin AWS, Terraform mutante, commits, push, PR ni merge. No hay bloqueos de diseño pendientes; las restricciones de la cuenta y el ensayo remoto quedan documentados como comprobaciones operativas.

## Notas de implementación G2 (coder)

- Rol coder nativo `gpt-6.1-sol`, high; ronda 0, issue/rama/base/PR del handoff
  conservados. Implementación local sin AWS, despliegue, login real, push o PR.
- Git resuelto en Ubuntu oficial noble-updates para amd64/arm64:
  `1:2.43.0-1ubuntu7.4`, incluyendo git-man. El instalador comprueba que la
  versión exacta no tenga un origen conflictivo ajeno a Ubuntu y no hace downgrade.
- nvm `v0.42.0` confirmado con `git ls-remote` al commit previsto. El código de
  Codex `rust-v0.173.0/codex-rs/cli/src/login.rs` confirma `log_dir` para
  `codex-login.log` y el status de ChatGPT. El paquete oficial Claude `2.1.335`
  confirmó `--claudeai`, `--setting-sources` y `CLAUDE_CODE_DEBUG_LOGS_DIR`;
  inspección/help únicamente, sin usar credenciales ni ejecutar login.
- Ajustes técnicos dentro del diseño: se ignoran configuraciones globales Git
  durante clone para impedir rewrites/hooks, conservando el helper HTTPS fijo de
  gh; se usa grupo foreground real con timeout para que el deadline alcance
  también los hijos de los CLIs sin perder TTY. Prueba PTY confirma ese límite.
  Configuración administrada Claude queda pendiente por revisión antes de auth
  si puede impedir garantizar el destino temporal de diagnósticos; no se altera.
- Pruebas mock dirigidas: 42 casos de setup/idle (incluyen flujo completo y
  segunda ejecución conservando identidad, repos y sesiones), sin root/red/AWS.
  El supervisor Linux proc/systemd/montaje y las instalaciones firmadas reales
  siguen pendientes del ensayo humano autorizado descrito arriba; no se afirman
  validados por los mocks. El gate completo y su resultado final se entregan con
  el HEAD del commit al orquestador.
- El primer gate detectó un falso positivo genérico de gitleaks en dos nombres
  de campos SSM adyacentes (`s3KeyPrefix`/`s3EncryptionEnabled`). Reordenar la
  allowlist de esquema eliminó el falso positivo; no se cambió el scanner ni
  se añadieron excepciones. El gate siguiente quedó verde sin fugas.


## G3 — única ronda de fix (ronda 1)

- Handoff: issue #7, PR draft https://github.com/gsulloa/agent-host-infra/pull/8,
  misma rama/base; coder `gpt-6.1-sol` high, reviewer `gpt-6-astra` high.
  Hallazgos P2 de la revisión sobre `c2c1ca0`: el transporte SSM pierde el
  exit remoto y Git `--global` puede elegir la configuración XDG enlazada.
- Para comunicar el resultado sin grabar/parsing de login, el CLI genera un id
  interno de 32 hex minúsculas desde `/dev/urandom`, lo valida y serializa con
  jq. El comando pasa solo `--request <id>` al supervisor. Una comprobación
  fija exige protocolo v2, de modo que un bundle anterior no abre un login
  sin canal compatible. Ninguna respuesta personal llega a Run Command.
- El supervisor crea estado root-owned privado en `/run/agent-host/setup-results`;
  almacena solo epoch, id, versión y código enum 0/1/2/130. Su EXIT publica de
  forma atómica después de limpiar hold/procesos/diagnósticos, también ante
  fallo de preflight. Una consulta fija `--result <id>` verifica propietario,
  modos, correlación, edad y enum, y consume el registro una sola vez. Un
  resultado ausente/corrupto/de otra ejecución o fallo de lectura/publicación
  jamás implica éxito. La interrupción local prevalece con 130; otro fallo de
  transporte produce 1. q/EOF en preparación root coincide con 130 y deadline2.
- Desconexión/SIGKILL puede impedir publicación: se informa resultado no confirmado,
  conservando el máximo de la lease y el timeout de procesos. La consulta no
  crea/renueva holds. Los registros no recogidos carecen de información personal,
  tienen validez de 70 minutos, se purgan al siguiente setup si su propiedad/edad
  son verificables y se eliminan al reiniciar tmpfs. No se añade servicio,
  recurso AWS, permiso IAM ni logging; no se captura la salida interactiva.
- La identidad Git, su resumen y el helper verifican `~/.gitconfig`, la ruta
  global XDG efectiva y sus ancestros antes de leer o escribir. Se conservan
  archivos XDG válidos y sus claves ajenas; symlinks/overrides externos quedan
  pendientes sin modificación. El guard se repite tras las respuestas antes
  de escribir. Las regresiones usan Git real bajo HOME temporal, sin login.
- Validación dirigida y gate de esta ronda se entregan sobre el HEAD corregido;
  no se ejecuta AWS, Terraform mutante, despliegue, login real, push o comentarios.
  El ensayo humano del host/SSM sigue pendiente; no se sustituye por los mocks.
