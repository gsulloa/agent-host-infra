# Issue #4 — Preparación para el primer uso

## Handoff y estado

- Rol: planner; modelo efectivo: `gpt-6.1-sol`, razonamiento high.
- Issue: https://github.com/gsulloa/agent-host-infra/issues/4 — «fix: cerrar fallos de preparación para el primer uso del host».
- Plan: `.claude/plans/4-first-use-readiness.md`.
- Rama: `fix/4-first-use-readiness`; base: `main` (`18aa275` al planificar).
- PR: pendiente; etapa: G1; ronda: 0.
- Resultado previo entregado por orquestador: 49/53 tests pasan; cuatro fallos por dos fixtures de logs ausentes. Terraform validate, TFLint, Trivy, Checkov, ShellCheck y shfmt pasan. Reproducción del CLI con AWS falso: usa `us-east-1`/`6767` aunque el archivo indique `eu-west-1`/`8888`.
- El planner leyó la issue con `gh issue view 4`, contratos y código; no ejecutó AWS ni Terraform ni implementó cambios. Los resultados previos no sustituyen los gates del nuevo HEAD.

## Objetivo y alcance

Cerrar los fallos locales que impiden preparar un primer despliegue supervisado:
restaurar fixtures, tolerar la demora de attachment del EBS, impedir el arranque
del runtime sin su filesystem persistente, respetar la configuración del CLI y
probar estas regresiones sin AWS, root ni red. Actualizar el runbook con lo que
queda por validar por un humano.

Exclusiones: no desplegar ni operar AWS, no ejecutar apply/destroy/state/import,
no cargar secretos ni generar archivos locales de producción, no modificar
IAM/SG/Terraform, no añadir runtimes ni Tailscale, no afirmar aceptación real de
AWS o Paseo. No ampliar la lógica del watcher ni el parser de métricas.

## Evidencia y causas

1. `.gitignore` ignora `*.log`; los dos fixtures esperados por
   `host/runtimes/paseo/tests/activity.bats` no están versionados. El parser ya
   permite expresar seis peticiones recientes, ventanas antiguas y claves
   excluidas; faltan los datos de prueba, no una nueva política de actividad.
2. Terraform crea `aws_volume_attachment.data` después de la instancia.
   `host/core/bin/agent-host-mount-data` descubre dispositivos una sola vez:
   puede fallar antes de que el attachment esté visible.
3. El helper excluye el root mediante `PKNAME`/basename, pero no falla de forma
   segura cuando no resuelve esa identidad y acepta directamente el resultado
   de `blkid -L`. Un disco con particiones tampoco debe considerarse vacío
   porque su nodo de disco no tenga una firma de filesystem. Estas rutas deben
   quedar protegidas antes de introducir reintentos o permitir `mkfs`.
4. El provisioner monta antes de instalar el runtime y escribe UUID en fstab,
   con `nofail`. En reinicios fstab puede fallar sin impedir el boot;
   `runtime.service` solo depende de red y secretos y puede escribir en el root.
5. `bin/agent-host` asigna defaults antes de `load_config`; el loader solo carga
   valores vacíos, por lo que región y puertos del archivo pierden ante defaults.
   Además retorna antes de completar la inicialización si no existe el archivo.
6. `scripts/check.sh` ya poda `.terraform`, `.git` y `node_modules` al descubrir
   scripts. El primer test de `tests/static/repo-invariants.bats` todavía usa
   `grep -ri` sin exclusiones y puede recorrer proveedores binarios/cache.

## Diseño y alternativas

Se eligen cambios locales en los puntos existentes: bucle acotado de discovery
antes de montar; dependencia de systemd sobre el montaje generado por fstab y
comprobación de mountpoint; carga de configuración antes de defaults.

Se descartan un sleep fijo (no comprueba que aparezca el disco), un servicio
nuevo que reformatee/migre datos en cada boot (más complejidad y riesgo) y
cambiar el grafo Terraform para ejecutar todo el aprovisionamiento después del
attachment (amplía recursos/ciclo sin resolver por sí solo el reinicio). El
reinicio normal usa el UUID de fstab; la recuperación se hace remontando y
reiniciando el runtime o volviendo a provisionar, con pasos humanos explícitos.

### Descubrimiento seguro y espera del EBS

- Mantener la resolución por filesystem etiquetado y, si no existe, el único
  disco vacío de tamaño esperado (tolerancia actual de 5 GiB). No inferir el
  disco por posición NVMe ni por orden de enumeración.
- Resolver de forma comprobable la identidad real del root y sus discos
  físicos antecesores antes de aceptar cualquier candidato, incluida la ruta
  por etiqueta. Usar identidad canónica de bloque/MAJ:MIN y topología de
  `lsblk`/`findmnt`; no confiar en comparar basenames de aliases. Si root,
  topología o comandos de discovery no se pueden interpretar, abortar sin
  formatear. Cubrir root particionado, root como disco entero y aliases.
- No aceptar candidatos que sean root, sus antecesores, discos con particiones,
  firmas existentes o montados/en uso. No borrar firmas ni sobrescribir datos.
  Un volumen con filesystem válido y etiqueta esperada se monta sin `mkfs`;
  una etiqueta que apunte al root se rechaza. Si hay varias coincidencias
  etiquetadas o varios discos elegibles, abortar con explicación accionable.
- Repetir discovery únicamente mientras falta un candidato y la evaluación es
  segura. Ambigüedad, root desconocido o conflicto de datos son errores, no
  motivos para elegir otro disco ni esperar indefinidamente.
- Tiempo predeterminado aproximado máximo de dos minutos: intentos finitos
  separados por unos 5 s; admitir parámetros `AGENT_HOST_DATA_*` de intentos e
  intervalo para pruebas rápidas y ajustes operativos. Validar números y límites
  (intentos positivos, intervalo no negativo). Documentar nombres finales y
  tiempo total. No introducir SSM ni Terraform para configurar este detalle.
- Al agotarse: exit no cero, mensaje con tamaño esperado, espera agotada y
  sugerencia de comprobar attachment/etiqueta y ejecutar `make provision`.
  No escribir fstab/state ni invocar `mkfs`/`mount` antes de seleccionar con seguridad.
- Conservar UUID, etiqueta, idempotencia, `nofail`, ownership y dry-run; éste
  tampoco autoriza seleccionar el root. Si se detecta un mountpoint existente,
  verificar que corresponde al filesystem persistente esperado antes de dar
  éxito; rechazar bind mounts del root u otro volumen inesperado.

### Runtime y reinicios

- En la unidad Paseo declarar `RequiresMountsFor=/home/agent` y
  `ConditionPathIsMountPoint=/home/agent`. La primera trae y ordena el mount
  de fstab; la segunda impide arrancar cuando falta la entrada y el directorio
  existe sobre root. Mantener red, secretos y hardening actuales.
- Vincular la vida del runtime con `home-agent.mount` mediante
  `BindsTo=home-agent.mount` y ordenación correspondiente, para detener el
  runtime si el montaje desaparece. No reemplazar esto por un simple `After=`
  o una condición de existencia del directorio.
- Aplicar el mismo contrato al runtime `_template` y documentarlo en
  `docs/runtimes.md`; esto mantiene consistente la plantilla sin añadir runtimes.
- No crear una unidad root que haga `mkfs` durante cada boot. Mantener recuperación
  deliberada: revisar logs/attachment, remontar mediante provisioner, resetear
  unidades fallidas si procede y reiniciar/verificar runtime. Tras recuperar,
  verificar el UUID y un archivo persistente antes de reanudar trabajo.

### Precedencia del CLI

- Registrar/consultar presencia de variables originales, cargar archivo como
  pares literales y aplicar defaults una vez al final, también sin archivo.
  Precedencia: entorno explícito > archivo > defaults. Nunca `source`/`eval`.
- Aclarar semántica: una variable explícitamente vacía no se reemplaza por el
  archivo; los campos que necesitan valor usan su default o validación final
  actual. Campos opcionales vacíos siguen vacíos. Probar ese caso.
- Cubrir `AWS_REGION`, `LOCAL_PORTS`, `INSTANCE_ID`, opciones opcionales y los
  timeouts ya inicializados. Mantener `AGENT_HOST_CONFIG` como selector externo,
  no permitir que el archivo cambie el entorno operativo arbitrariamente
  (`PATH`, `HOME`, `BASH_ENV`, etc.); cargar solo las claves soportadas por CLI.
- Conservar parsing literal de espacios y `=` en valores, comentarios y claves
  inválidas ignorados, y port explícito de `tunnel` por encima de `LOCAL_PORTS`.

## Archivos previstos

| Archivo | Cambio |
| --- | --- |
| `.gitignore` | Excepciones exactas para los dos fixtures; seguir ignorando logs operativos |
| `host/runtimes/paseo/fixtures/daemon-log-empty.log` | Fixture vacío/inactivo versionado |
| `host/runtimes/paseo/fixtures/daemon-log-metrics.log` | JSONL sintético con suma útil 6, ruido excluido y evento viejo |
| `host/core/bin/agent-host-mount-data` | Discovery seguro, espera acotada y mensajes |
| `host/runtimes/paseo/runtime.service` | Dependencia/guardia sobre mount persistente |
| `host/runtimes/_template/runtime.service` | Mismo contrato de montaje |
| `bin/agent-host` | Carga y precedencia de configuración |
| `tests/core/mount-data.bats` y helper/fixtures mínimos asociados | Regresiones herméticas del montaje |
| `tests/cli/config.bats` y fake AWS mínimo asociado | Regresiones de configuración por argv capturados |
| `tests/static/repo-invariants.bats` | Evitar cachés/binarios y verificar fixtures versionados |
| `tests/contract/runtime-contract.bats` | Contrato explícito de dependencia/guardia de montaje |
| `README.md`, `docs/operations.md`, `docs/runtimes.md`, `tests/README.md` | Configuración, arranque, recuperación, pruebas y aceptación humana |
| `.agent-host.env.example` | Anotar precedencia si sirve para que ejemplo/runbook concuerden |

No se esperan cambios en Terraform, IAM, SG, watcher, pipeline o configuración
global. `scripts/check.sh` solo se ajustará si una evidencia concreta demuestra
que su poda actual no cubre el nuevo test; no refactorizar el gate.

## Secuencia para coder

1. Leer handoff/issue y este plan. Añadir regresiones, ejecutar las relevantes
   contra comportamiento anterior y registrar qué fallos demuestran cada bug.
2. Restaurar los dos fixtures sintéticos y excepciones de gitignore exactas.
3. Asegurar la selección/exclusión del root y disco ocupado; después añadir
   espera y timeout. Conservar camino de montaje normal e idempotente.
4. Aplicar contrato systemd al runtime y plantilla; añadir las aserciones de
   unidad y documentar que su ejecución real queda para un host Linux humano.
5. Corregir loader/defaults y ejecutar CLI con `aws` falso en PATH.
6. Limitar búsqueda estática a fuentes (poda o `git grep` sobre rutas de código),
   preservando detección de nombres de runtime reales en las capas genéricas.
7. Actualizar runbook y mapa de pruebas. Ejecutar suites focales y `make check`.
   Revisar diff y staged files para confirmar ambos logs incluidos y ausencia
   de secretos/state/cachés. Commit solo en rama de issue; sin push/PR/merge.
8. Entregar HEAD y resultados completos al orquestador; reviewer ejecutará
   `make check-strict` sobre HEAD actual. Máximo una ronda de fix del pipeline.

## Pruebas y aceptación local

Todos los tests nuevos deben ejecutarse sin red/root/AWS ni dispositivos reales:
PATH con fakes para `findmnt`, `lsblk`, `blkid`, `sleep`, `mkfs.ext4`, `mount`,
`mountpoint`, `systemctl`, `chown` y otros efectos según el camino probado.
Los efectos peligrosos deben fallar o escribir únicamente un journal en el
temporal. Para ramas de éxito completas, usar rutas de prueba controladas para
fstab/config/mountpoint si hace falta; defaults reales no cambian. No usar sudo,
loop devices, systemd local ni escribir `/etc` o `/home`. Dry-run es útil pero
no sustituye la aserción de que un disco válido solo se formatea cuando toca.

| Área | Casos que deben quedar probados |
| --- | --- |
| Fixtures | Ambos archivos existen y están en `git ls-files`; otros logs siguen ignorados; los cuatro tests fallidos vuelven a pasar, incluido total útil 6 |
| Espera | Cero candidatos inicialmente, aparece después y funciona; nunca aparece y se agota en número finito de intentos; cuenta de sleeps verificable sin dormir realmente |
| Seguridad EBS | Root particionado y entero excluidos; root no identificable aborta; label/alias apuntando a root rechazado; candidatos múltiples/etiquetas duplicadas abortan; disco con hijos/firma/montaje existente nunca se formatea |
| Montaje | Filesystem etiquetado existente no llama mkfs; disco nuevo seguro se formatea y monta con UUID; rerun sobre volumen correcto es idempotente; mountpoint equivocado se rechaza; error/timeout no modifica fstab/state |
| Unidad | Cada unidad runtime exige mount, ordenación, guardia de mountpoint y vínculo con mount; dependencias de secretos/hardening conservadas |
| CLI | Sin archivo usa defaults; archivo usa `eu-west-1`/`8888`; entorno usa valores distintos sobre archivo; overrides parciales; vacíos explícitos; puerto posicional de tunnel; espacios/`=` literales; archivo no ejecuta comandos ni cambia PATH |
| Búsqueda estática | Caché/proveedor bajo `.terraform` no afecta comprobación; código real en capa genérica con nombre de runtime sigue detectándose; no degradar la comprobación a ignorar binarios sin limitar árbol |

El test de fixtures versionados requiere staging antes del gate final del coder:
un archivo presente/ignorado por accidente no satisface la aceptación.
No copiar texto del plan como falso runtime en capas genéricas.

Comandos del coder: `bats tests/core/mount-data.bats tests/cli/config.bats`,
`bats tests/contract tests/static`, `bats host/runtimes/paseo/tests`, `make check`.
El reviewer debe ejecutar además `make check-strict` en el HEAD revisado.
Reportar herramientas ausentes, skips, comando/exit y suites ejecutadas. El gate
completo incluye Terraform fmt/init backend=false/validate, TFLint, Trivy,
Checkov, ShellCheck, shfmt, Bats, `scripts/check-codex.py` y Gitleaks; no declarar
verde estricto con omisiones ni equivaler una suite focal al gate completo.

## Seguridad, blast radius y costos

- IAM: sin cambios ni permisos nuevos; CLI y materializador conservan sus
  identidades/alcance. Los tests no usan perfiles ni credenciales reales.
- SG/red: sin cambios, cero ingress, SSM/relay según diseño existente. Sin NAT,
  EIP, endpoints ni acceso remoto adicional. IMDSv2 permanece obligatorio.
- Secretos: solo datos de prueba sintéticos; no incluir credenciales, links de
  pairing, tfvars de producción, backend, `.agent-host.env`, planes ni state.
  Conservar SSM SecureString/KMS y materialización en `/run` con permisos 0600.
- Datos: principal blast radius es el helper root que puede formatear; debe
  fallar cerrado ante duda y conservar filesystem/UUID. No quitar cifrado,
  `prevent_destroy`, protección de terminación ni activar flags destructivos.
- Recursos y costo: cero recursos nuevos o cargos de despliegue durante el
  pipeline. El host existente se cobra mientras corre; la espera puede añadir
  aproximadamente dos minutos de aprovisionamiento. EBS, snapshots y otros
  componentes persistentes existentes siguen cobrando con EC2 detenida.
- Apagado: conservar timer, defaults de inactividad y tope, boot grace, hold y
  pin. Fallar el runtime no debe desactivar el watcher ni mantener la VM
  encendida indefinidamente. El apagado/persistencia real requiere ensayo humano.

## Aceptación real pendiente para humano (documentar, no ejecutar)

1. Preparar bootstrap/backend y valores no secretos locales, revisar planes y
   aplicar con credenciales humanas. Documentar orden coherente: los placeholders
   SSM existen tras apply; reemplazarlos fuera del repo y volver a provisionar.
2. Cargar contraseña de Paseo, autenticación de los agentes elegidos y token de
   remote start si se habilita; verificar materialización sin imprimir valores.
3. Generar `.agent-host.env`, confirmar región/puertos, conectar por SSM,
   comprobar `findmnt /home/agent` con UUID esperado y health/runtime; realizar
   pairing sin guardar su enlace sensible en evidencias públicas.
4. Crear un archivo marcador en EBS, ejecutar un agente y observar señales de
   actividad para la versión fijada; dejarlo inactivo y verificar apagado,
   despertar y comprobar que marcador/config/sesiones persisten.
5. Reiniciar con EBS presente: montaje precede al runtime. En ensayo controlado
   de ausencia/fallo de montaje, comprobar que el runtime no arranca/escribe en
   root; restaurar attachment/UUID, recuperar mount y arrancar runtime. No
   formatear volúmenes durante esta prueba.
6. Conservar `[a verificar]` en detalles empíricos Paseo hasta tener evidencia
   real. Un gate local verde no valida relay, pairing, formatos reales, tiempos
   SSM, snapshots ni apagado EC2.

## Gate G1

PLAN: READY. Alcance, archivos, decisiones, aceptación, regresiones, riesgos y
acciones humanas definidos; ninguna pregunta bloqueante para implementar.
