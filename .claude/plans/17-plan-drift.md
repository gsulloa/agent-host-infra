# Issue #17: el plan de prod propone reemplazar la instancia detenida, reescribir secretos y borrar las alertas por email

## Handoff y estado

- Issue: https://github.com/gsulloa/agent-host-infra/issues/17. Leída completa con `gh issue view 17 --repo gsulloa/agent-host-infra`.
- Plan: `.claude/plans/17-plan-drift.md` (este archivo, sin commitear).
- Rama: `fix/17-plan-drift`. Base: `main` (`70855f6`). PR: pendiente.
- Rol: planner. Modelo: Claude `opus` (Claude Code, según MODELS.md). Etapa G1, ronda 0.
- Coder previsto: Claude `sonnet`. Reviewer: Claude `opus`.
- Resultados previos: plan real de prod (read-only, instancia detenida) que terminó en error por `prevent_destroy`; resumen `2 to add, 5 to change, 3 to destroy`. El texto del plan contiene ID de cuenta, ARNs y un email personal: **no** copiarlos a commits, PR, issue ni a este repo. En este plan se usan placeholders (`<account>`, `<key-id>`, `<email>`).
- Ninguna etapa de este plan opera AWS ni ejecuta Terraform mutante. Nada de esto autoriza un despliegue. El `terraform plan` real de verificación lo corre el orquestador/colaborador general después del merge y solo con autorización expresa del usuario.

## Diagnóstico verificado

Verificación hecha contra el código de `main` y contra el código fuente del provider `hashicorp/aws` **v6.74.0** (versión del lock de `envs/prod`), descargado a un directorio temporal (`internal/service/ssm/parameter.go`, `internal/service/ec2/ec2_instance.go`) y el schema obtenido con `terraform init -backend=false` + `terraform providers schema -json` en `/tmp`.

### 1. `associate_public_ip_address` fuerza el reemplazo con la instancia detenida

- Schema: `associate_public_ip_address` es `Optional + Computed + ForceNew` (`ec2_instance.go:304-309`).
- Read: el provider fija el atributo como `primaryNetworkInterface.Association != nil` (`ec2_instance.go:3453`), o `instance.PublicIpAddress != nil` si no hay ENI primaria (`:3472`).
- Una IPv4 pública autoasignada se libera al detener la instancia, así que la ENI detenida no tiene `Association` → el refresh guarda `false`. Config (`modules/host/compute.tf:26`) dice `true` → diff `false -> true` con `ForceNew` → reemplazo. Con la instancia `running` la asociación existe → `true` → sin diff. El atributo "aletea" según el estado de la instancia, que normalmente está detenida.
- El resto de los `~`/`+`/`-` del bloque `aws_instance.host` en el plan (user_data, cpu_options, ebs_block_device, etc.) son consecuencias del reemplazo, no drift propio. `user_data`, `ami` y `tags["IdleShutdown"]` ya están en `ignore_changes`.

Opciones evaluadas:

| Opción | Detenida | Running | Instancia nueva | Contras |
| --- | --- | --- | --- | --- |
| A. Mantener `associate_public_ip_address = true` + `ignore_changes` | sin diff (cambio ignorado) | sin diff | recibe IP pública explícitamente (el ignore no afecta a la creación) | un cambio futuro a `false` en config sería ignorado silenciosamente (mitigado con test estático) |
| B. Quitar el atributo y depender de `map_public_ip_on_launch = true` (`modules/network/main.tf:74`) | sin diff (`Optional+Computed` ausente en config → conserva el valor de state) | sin diff | recibe IP por la subred; el provider usa `SubnetId` en lugar de `NetworkInterfaces` (`ec2_instance.go:3045-3055`) | acopla la IP pública a otro módulo; se pierde la intención explícita junto al `#checkov:skip=CKV_AWS_88`; un cambio futuro de la subred cambiaría la VM nueva sin aviso en el módulo host |

Decisión: **opción A**. Ambas dejan el plan sin cambios en los dos estados, pero A conserva la intención explícita en el recurso que la necesita (egress sin NAT), mantiene el skip de checkov con sentido y no cambia el comportamiento de creación. No hay cambio de red ni de seguridad: la misma subred pública, el mismo SG sin ingress.

### 2. `key_id` alias vs ARN en SecureString de secretos

Causa:

- La config pasa `key_id = var.kms_key_arn`, que en `envs/prod/main.tf` es `data.aws_kms_alias.agent_host.target_key_arn` (ARN de la clave).
- La documentación de operación (`README.md:59`, `docs/operations.md:101-102`, `envs/prod/README.md:29-30`, `docs/remote-start.md:17-18`, `modules/remote_start/README.md:28`, `docs/control-app.md:47-49`) indica cargar los valores reales con `aws ssm put-parameter --overwrite ... --key-id alias/agent-host`.
- SSM guarda el `KeyId` tal como se envió en el último `PutParameter`. El provider lee `key_id` desde `DescribeParameters` (`resourceParameterFlatten`: `d.Set(key_id, paramMetadata.KeyId)`, `parameter.go`). Por eso el state refrescado de `/agent-host/remote-start/token` y `/agent-host/runtime/paseo/daemon_password` contiene `alias/agent-host` y la config el ARN → update in-place. Es la misma CMK.
- `common_secret[*]` no aparece en el diff: en AWS conservan el ARN (lo más probable: siguen con el placeholder o se escribieron sin cambiar el `KeyId`). No es verificable sin AWS y no bloquea: la solución cubre ambos casos.
- `control_app` (`modules/control_app/ssm.tf`) tiene el mismo patrón (`key_id = var.kms_key_arn` + docs con alias). Hoy `enable_control_app = false`, por lo que no existen; tendrían el mismo drift después del primer `put-parameter` documentado.

Comportamiento del provider en el update (`resourceParameterUpdate`, `parameter.go:379-439`):

- Si cambia cualquier atributo salvo `overwrite`/tags, llama a `PutParameter` con `Overwrite = true` (recurso existente sin `overwrite` en config, `shouldUpdateParameter`), `Type`, `Tier`, `KeyId` (si cambió y es SecureString) y **`Value = d.Get("value")`**.
- Con `ignore_changes = [value]`, el valor planificado es el del state previo, y el Read guarda en state el valor **descifrado** (`findParameterByName(..., withDecryption=true)` → `d.Set("value", param.Value)`, `parameter.go:294,349-355,465-469`). Es decir: el apply reescribiría el secreto real con el valor leído en el refresh, creando una nueva versión.
- Riesgos concretos: (a) un plan guardado (`-out`) aplicado después de una rotación fuera de banda revierte el secreto al valor anterior; (b) con `-refresh=false` o state viejo se escribe un valor obsoleto; (c) bumps de versión/historial; (d) el archivo de plan contiene el secreto. No escribe `REPLACE_ME`, pero sí es una escritura innecesaria de secretos por Terraform.

Opciones evaluadas:

- Normalizar la config a `"alias/agent-host"`: resolvería los dos parámetros con drift pero generaría el diff inverso en `common_secret[*]` (que en AWS tienen el ARN) → rechazada.
- Re-escribir en AWS los dos secretos con el ARN para alinear: implica escribir secretos y operar AWS → rechazada.
- **Elegida: `ignore_changes = [value, key_id]`** en los cinco SecureString de secretos (`common_secret`, `runtime_secret`, `remote_start_token`, `control_app.token`, `control_app.session_key`). En la creación se sigue usando el ARN de la CMK; después, Terraform no vuelve a tocar ni valor ni clave. No requiere escribir valores.
- Contrapartida: Terraform deja de detectar que alguien cambie la clave (por ejemplo omitir `--key-id` y caer en `alias/aws/ssm`). Mitigación: comprobación read-only en la checklist previa al apply (`describe-parameters` debe mostrar `alias/agent-host` o el ARN de la CMK) y nota en docs: siempre `--key-id alias/agent-host`.

Hallazgo adicional (fuera de alcance, ver Seguimientos): como el Read guarda el valor descifrado, **los valores reales de los secretos ya están en el state remoto** tras cualquier refresh posterior a cargarlos. `modules/host/README.md:66` afirma "El state solo contiene el placeholder", lo cual es falso. Este plan corrige la frase; la migración a `value_wo` es otra issue.

### 3. `alert_email` ausente borra las alertas

- `var.alert_email` (nullable, default `null`) controla `aws_sns_topic_subscription.email` (count) y los dos `notification` del budget (`modules/host/observability.tf:8-13,261-284`). El despliegue inicial lo pasó fuera de `terraform.tfvars`; sin él, el plan destruye la suscripción y quita ambas notificaciones del budget.
- `.gitignore` actual: `*.tfvars` (con excepción explícita solo para `envs/prod/terraform.tfvars`) y `*.tfvars.json`. Verificado con `git check-ignore -v`: `envs/prod/local.auto.tfvars` queda ignorado por `.gitignore:4:*.tfvars`. No hace falta cambiar `.gitignore`; se agrega un test que lo garantiza.
- Terraform carga automáticamente `*.auto.tfvars` del directorio de trabajo (`terraform -chdir=envs/prod` y `make plan` incluidos) y `TF_VAR_alert_email` del entorno (`make plan` lo hereda).
- Se agrega un bloque `check` en `envs/prod/main.tf` que emite **warning** (no error) si `alert_email` es `null`, para que un plan sin email lo diga explícitamente. `terraform validate` no lo evalúa con variables desconocidas, así que `make check` no se ve afectado.
- No se marca `alert_email` como `sensitive`: se usa en `count` y `for_each` de bloques dinámicos, donde un valor sensible provoca error o cambios de semántica. El email aparece en la salida del plan y en state; la checklist pide no pegar salidas de plan sin redactar.

### 4. Resto del plan

| Recurso | Acción | Veredicto |
| --- | --- | --- |
| `module.host.aws_budgets_budget.monthly` | quita dos `notification` | Inesperado; causa `alert_email` ausente. Se resuelve con el punto 3. |
| `module.host.aws_sns_topic_subscription.email[0]` | destroy | Ídem. |
| `module.host.aws_iam_role_policy.host` | update: agrega `DenyControlAppSecrets`, `DenyControlAppParentPathReads`, `DenyDecryptControlAppSecrets` | Esperado (#12, `modules/host/iam.tf:83-120`, incondicionales). Solo añade `Deny` → reduce privilegios. |
| `module.host.aws_s3_object.host_bundle` | replace (key = sha256 del bundle) | Esperado: el bundle cambió en #12/#13. Es destroy-then-create; ver Riesgos. Requiere aprobación humana explícita por ser un reemplazo. |
| `module.host.aws_ssm_parameter.bundle_key` | update de valor (String, no secreto) | Esperado, consecuencia del nuevo bundle. |
| `module.host.aws_instance.host` | replace | Inesperado; punto 1. |
| `remote_start_token[0]`, `runtime_secret["daemon_password"]` | update `key_id` | Inesperado; punto 2. |
| `module.control_app` | ausente | Esperado: `enable_control_app = false` en `terraform.tfvars`. |
| Warnings `data.aws_region.current.name` deprecado | warning | No bloquea; seguimiento aparte (no hay cambio de infraestructura). |

Plan esperado tras este fix (instancia detenida o encendida, con `alert_email` provisto, sobre `main` + esta PR que no toca `host/`): `1 to add, 2 to change, 1 to destroy` — reemplazo de `host_bundle`, update de `bundle_key`, update de `aws_iam_role_policy.host`. Nada sobre `aws_instance.host`, ningún SecureString, ningún recurso de alertas. Con `alert_email` ausente aparece además el warning del `check`.

## Alcance

Incluye:

- `ignore_changes` de `associate_public_ip_address` en `aws_instance.host`, con comentario.
- `ignore_changes = [value, key_id]` en los cinco SecureString de secretos, con comentario.
- `check "alert_email_configured"` (warning) en `envs/prod/main.tf`; descripción de la variable.
- Documentación de despliegue: `docs/operations.md` (inglés) y `envs/prod/README.md` (español), con cómo pasar `alert_email` y checklist previa al apply.
- Corrección de `modules/host/README.md` sobre secretos en state y `key_id`.
- Test estático nuevo `tests/static/plan-drift.bats` y entrada en `tests/README.md`.

Exclusiones:

- Cambios de red/seguridad: no se tocan subred, SG, IAM, KMS ni `map_public_ip_on_launch`.
- No se cambian las órdenes `--key-id alias/agent-host` de la documentación (siguen siendo correctas).
- No se migra a `value_wo`, no se mueve el secreto fuera del state, no se corrige el warning de `aws_region.name` (seguimientos).
- No se toca `host/` (cambiaría el sha del bundle) ni `.gitignore`.
- Sin `terraform plan/apply`, sin AWS, sin commits/push por parte del planner.

## Archivos y pasos

### Paso 1 — `modules/host/compute.tf`

En el `lifecycle` de `aws_instance.host`:

```hcl
  lifecycle {
    prevent_destroy = true
    # associate_public_ip_address is read from the primary ENI association,
    # which AWS releases while the instance is stopped (the normal state). The
    # provider then reads false and, since the attribute is ForceNew, plans a
    # replacement. The value only matters at launch; the subnet stays public
    # and the security group has no ingress.
    ignore_changes = [ami, user_data, tags["IdleShutdown"], associate_public_ip_address]
  }
```

No cambiar `associate_public_ip_address = true` ni los comentarios `#checkov:skip`.

### Paso 2 — `modules/host/ssm.tf`

En `common_secret`, `runtime_secret` y `remote_start_token`, cambiar `ignore_changes = [value]` por `ignore_changes = [value, key_id]` y añadir, una sola vez sobre el primer recurso (o en un comentario de cabecera del archivo), el motivo:

```hcl
# Secret values are set out of band with `put-parameter --overwrite --key-id
# alias/agent-host`. SSM then reports the alias as KeyId while the config uses
# the CMK ARN; any update would make the provider re-put the value read during
# refresh. Ignore both so Terraform never rewrites a secret after creation.
```

No tocar `aws_ssm_parameter.config` ni `bundle_key` (son `String`, no secretos).

### Paso 3 — `modules/control_app/ssm.tf`

Mismo cambio en `token` y `session_key` (`ignore_changes = [value, key_id]`) y ampliar el comentario existente de las líneas 1-2 con la razón de `key_id`.

### Paso 4 — `envs/prod/main.tf` y `envs/prod/variables.tf`

Añadir junto a los demás `check` (después de `tailscale_not_implemented`):

```hcl
check "alert_email_configured" {
  assert {
    condition     = var.alert_email != null
    error_message = "alert_email is not set: this plan removes the SNS email subscription and the budget notifications. Export TF_VAR_alert_email or set it in the gitignored envs/prod/local.auto.tfvars."
  }
}
```

En `envs/prod/variables.tf`, descripción de `alert_email`: `"Email for the alerts SNS topic and budget notifications. Pass it with TF_VAR_alert_email or envs/prod/local.auto.tfvars (gitignored); never commit it."`. Sin cambiar tipo, default ni `nullable`.

### Paso 5 — `envs/prod/README.md` (español)

Reemplazar el paso 4 "Revisa y aplica" por:

- Cómo pasar `alert_email` sin commitearlo:
  - `export TF_VAR_alert_email='<email>'` antes de `terraform plan`/`make plan`, o
  - `envs/prod/local.auto.tfvars` con `alert_email = "<email>"` (ya cubierto por `*.tfvars` en `.gitignore`; comprobar con `git check-ignore -v envs/prod/local.auto.tfvars`).
  - Nunca en `terraform.tfvars`. Si se omite, el `check` `alert_email_configured` avisa y el plan borra la suscripción y las notificaciones del budget: no aplicar.
- `terraform plan -out=prod.tfplan` y `terraform apply prod.tfplan` (`*.tfplan` ya ignorado); aplicar pronto, no rotar secretos entre plan y apply; borrar el archivo después (contiene valores sensibles del state).
- **Checklist previa al apply** (todas deben cumplirse; si no, no aplicar):
  1. Cuenta/perfil verificados (`aws sts get-caller-identity`), sin pegar el ID en PR/issues.
  2. Instancia: anotar si está `running` o `stopped`; el plan no debe mostrar cambios en `module.host.aws_instance.host` en ninguno de los dos estados.
  3. Secretos: ningún `aws_ssm_parameter` SecureString (`common_secret`, `runtime_secret`, `remote_start_token`, `control_app` token/session_key) aparece con update/replace/destroy; solo se admite su creación como placeholder al habilitar un módulo. Comprobación read-only de la clave: `aws ssm describe-parameters --parameter-filters Key=Name,Option=BeginsWith,Values=/agent-host/ --query "Parameters[?Type=='SecureString'].[Name,KeyId]" --output table` → cada `KeyId` es `alias/agent-host` o el ARN de la CMK de `alias/agent-host`, nunca `alias/aws/ssm`.
  4. Alertas: sin warning de `alert_email_configured`; nada destruye `aws_sns_topic_subscription.email[0]` ni quita `notification` de `aws_budgets_budget.monthly`.
  5. Resto: solo cambios explicados por PRs mergeadas (p. ej. `aws_iam_role_policy.host`, `bundle_key`). El reemplazo de `aws_s3_object.host_bundle` es el único reemplazo esperable y necesita aprobación humana explícita; cualquier otro destroy/replace bloquea el apply.
  6. No compartir la salida del plan sin redactar ID de cuenta, ARNs y emails.
- Mantener el párrafo existente sobre quién puede desplegar.

En "Costos", añadir que las alertas por email requieren `alert_email` en cada plan.

### Paso 6 — `docs/operations.md` (inglés)

- Nueva sección `## Deploy (plan and apply)` antes de `## Deployment authorization and destructive actions`, con el mismo contenido del paso 5 en inglés (cómo pasar `alert_email` con `TF_VAR_alert_email` o `envs/prod/local.auto.tfvars`; plan guardado; checklist "Pre-apply checklist" con instance / secrets / alerts / other changes / redaction). Explicar en una frase por qué el plan ya no reemplaza la instancia detenida y por qué los SecureString ignoran `value` y `key_id`.
- En `## Secrets`, tras el ejemplo de `put-parameter`: "Always pass `--key-id alias/agent-host`. Terraform ignores `value` and `key_id` after creation, so it will not detect a parameter re-encrypted with another key; the pre-apply checklist verifies it."
- En `## Cost`, mantener la frase existente y enlazar a la nueva sección para `alert_email`.

### Paso 7 — `modules/host/README.md`

En `## Secretos`: cambiar `ignore_changes = [value]` por `ignore_changes = [value, key_id]` y reemplazar "El state solo contiene el placeholder." por: "Terraform no reescribe valores ni clave tras la creación, pero el provider guarda en el state el valor descifrado al refrescar: el state remoto contiene los secretos reales y debe protegerse como tal." Añadir en la sección de cómputo/red (o donde se describa la instancia) que `associate_public_ip_address` está en `ignore_changes` porque se lee `false` con la instancia detenida.

### Paso 8 — `tests/static/plan-drift.bats` (nuevo)

Estilo de `tests/static/repo-invariants.bats` (`setup` hace `cd` a la raíz). Debe funcionar con awk/grep de macOS (BSD) y GNU: sin `\b`, sin `gawk`, sin `grep -P`. Sin AWS ni red.

Helper `securestring_violations <root>`:

- Recorre `*.tf` bajo `<root>/modules` y `<root>/envs` excluyendo `.terraform`.
- Con awk, detecta `resource "aws_ssm_parameter" "<n>" {` y acumula el bloque contando llaves hasta cerrarlo; concatena las líneas del bloque en una sola cadena (para tolerar listas multilínea).
- Si el bloque contiene `type = "SecureString"` (espacios variables), exige: una lista `ignore_changes = [...]` que contenga los tokens `value` y `key_id` (separar por comas y espacios, comparar tokens exactos para no confundir `value` con `value_wo`), y `prevent_destroy = true`.
- Imprime `archivo:recurso` por cada violación en stdout y, en una línea final `SECURESTRING_COUNT=<n>`, el número de bloques SecureString encontrados. Retorna 1 si hay violaciones.

Tests:

1. `"secret SecureString parameters ignore value and key_id and prevent destroy"`: corre el helper sobre el repo; status 0 y `SECURESTRING_COUNT` ≥ 5 (evita un pase vacío si el parser deja de reconocer bloques).
2. `"SecureString scan detects a missing key_id ignore"` (autotest con `mktemp -d`): fixture `modules/x/main.tf` con un SecureString `ignore_changes = [value]` → status ≠ 0 y la salida nombra el recurso; un `aws_ssm_parameter` `type = "String"` sin lifecycle no se reporta; corregido a `[value, key_id]` + `prevent_destroy = true` → status 0. Incluir un caso con `value_wo` en la lista que no satisfaga `value`. Limpiar el directorio.
3. `"stopped host plan does not replace the instance"`: el bloque `lifecycle` de `aws_instance.host` en `modules/host/compute.tf` incluye `associate_public_ip_address` en `ignore_changes`, y la línea `associate_public_ip_address = true` sigue presente; `modules/network/main.tf` conserva `map_public_ip_on_launch = true` (sin cambio de red).
4. `"alert_email stays out of the repo"`: `envs/prod/main.tf` contiene `check "alert_email_configured"`; `git check-ignore -q envs/prod/local.auto.tfvars`; ningún archivo versionado `*.tf`/`*.tfvars` (`git ls-files '*.tf' '*.tfvars'`) contiene un patrón de email (`[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}` con `grep -E`).

### Paso 9 — `tests/README.md`

Añadir el bullet: "`tests/static/plan-drift.bats`: secret SecureStrings ignore `value`/`key_id` and keep `prevent_destroy` (with a parser self-test), the instance ignores `associate_public_ip_address` so a stopped host is not replaced, and `alert_email` is checked in prod but never committed."

### Paso 10 — Gate

`make fmt` (solo formato), `make check` y `make check-strict`. Informar herramientas ausentes. Revisar `git diff` para confirmar que no hay emails, IDs de cuenta, ARNs reales ni archivos `*.tfvars`/state/plan.

## Criterios de aceptación

- [ ] `aws_instance.host` tiene `associate_public_ip_address` en `ignore_changes`, mantiene `associate_public_ip_address = true` y `prevent_destroy`; con la instancia detenida el plan ya no propone reemplazarla (verificación real post-merge).
- [ ] Los cinco SecureString de secretos tienen `ignore_changes = [value, key_id]` y `prevent_destroy = true`; el plan real no propone updates sobre ellos (verificación real post-merge).
- [ ] `check "alert_email_configured"` presente; documentado en `docs/operations.md` y `envs/prod/README.md` cómo pasar `alert_email` con `TF_VAR_alert_email` o `envs/prod/local.auto.tfvars`; `.gitignore` lo cubre (test).
- [ ] Checklist previa al apply (instancia, secretos, alertas, otros cambios, redacción) en ambos documentos.
- [ ] `modules/host/README.md` ya no afirma que el state solo contiene el placeholder.
- [ ] `tests/static/plan-drift.bats` pasa y su autotest detecta un SecureString sin `key_id` ignorado.
- [ ] `make check-strict` verde.
- [ ] Ningún email, ID de cuenta ni ARN real en el diff.

Verificación real (fuera del pipeline, solo con autorización expresa del usuario, perfil/cuenta verificados, después del merge): `terraform plan` en `envs/prod` con `alert_email` provisto y la instancia detenida → `1 to add, 2 to change, 1 to destroy` limitado a `host_bundle` (replace), `bundle_key` y `aws_iam_role_policy.host`. Opcionalmente repetir con la instancia encendida → mismo resultado. El apply del reemplazo de `host_bundle` requiere aprobación humana explícita.

## Pruebas

- Nuevas: `tests/static/plan-drift.bats` (4 tests, incluido autotest del parser).
- Existentes que deben seguir verdes: `tests/static/control-app.bats` (busca `ignore_changes` en `modules/control_app/ssm.tf`; sigue presente) y `tests/static/remote-start.bats`.
- `terraform fmt -check -recursive` y `terraform validate` de cada root vía `make check-strict`; tflint/trivy/checkov/gitleaks si están instalados (ningún cambio altera sus hallazgos: no hay atributos de seguridad nuevos).

## IAM / SG / secretos (blast radius)

- IAM: sin cambios. El diff de `aws_iam_role_policy.host` del plan real viene de #12 y solo añade `Deny`.
- SG/red: sin cambios. `associate_public_ip_address` sigue en `true`; solo se deja de comparar en refresh. Subred pública con `map_public_ip_on_launch = true` y SG sin ingress intactos. Una instancia nueva seguiría recibiendo IP pública como hoy.
- Secretos: reduce el riesgo; Terraform deja de poder reescribir valores o re-cifrar secretos después de la creación. Contrapartida: un `put-parameter` con otra clave (p. ej. sin `--key-id`) pasa desapercibido para Terraform; la checklist lo verifica en modo read-only. No se escribe ni se lee ningún secreto en esta PR.
- Hallazgo existente: el state remoto contiene los valores descifrados de los SecureString (comportamiento del provider). Quien pueda leer el bucket de state y descifrar con la CMK puede leer los secretos. No cambia con esta PR; se documenta y se propone seguimiento.
- Email: no entra al repo; sigue presente en state y en la salida del plan (igual que hoy).

## Costos y apagado

- Costo: ninguno. No se crean recursos; solo `lifecycle`, un `check`, docs y tests.
- Apagado: sin cambios en el watcher, alarmas ni Lambda de heartbeat-stop. Mejora operativa: se puede planificar y aplicar con la instancia detenida (su estado normal) sin encenderla, lo que evita cómputo innecesario.
- Alertas: el `check` reduce el riesgo de perder las notificaciones del budget (control de costos) por un plan sin `alert_email`.

## Riesgos

- `ignore_changes` sobre `associate_public_ip_address`: un cambio futuro intencional a `false` sería ignorado. Mitigado: el test exige `true` y el comentario explica que el valor solo importa al lanzar; cambiarlo requeriría quitar el ignore deliberadamente.
- `ignore_changes` sobre `key_id`: pérdida de detección de re-cifrado con otra clave (ver arriba).
- Reemplazo de `host_bundle` (no causado por esta PR): es destroy-then-create; si el apply falla entre el borrado y la creación, `bundle_key` podría apuntar a un objeto borrado (el bucket es versionado; recuperable, y la instancia detenida no lo necesita hasta el siguiente arranque). Aplicar solo con aprobación humana y re-planificar si falla.
- El parser awk del test es heurístico (no es HCL completo); el autotest y el conteo mínimo reducen falsos pases.
- Variaciones del plan con la instancia `running` no observadas en el plan real; la verificación post-merge debe cubrir ambos estados si es posible.

## Seguimientos propuestos (no en esta PR; el orquestador decide si abrir issues)

1. Migrar los SecureString a `value_wo` + `value_wo_version` (Terraform ≥ 1.11 ya exigido) para que los secretos dejen de estar en el state; requiere plan propio porque cambiar `value` por `value_wo` provoca un update que haría `PutParameter`.
2. (Incorporado en esta PR, ver adenda.)
3. Sustituir `data.aws_region.current.name` por `.region` (warnings de deprecación).

## Adenda del orquestador (G2)

- `aws_s3_object.host_bundle` (`modules/host/bundle.tf`) incluye `lifecycle { create_before_destroy = true }`: la clave cambia con el sha256, así que el objeto nuevo no colisiona con el viejo y el reemplazo crea antes de borrar. Sin ciclo: `aws_ssm_parameter.bundle_key` depende de `host_bundle.key` y no al revés.
- Aserción estática en `tests/static/plan-drift.bats` (`host bundle is created before destroy without a dependency cycle`).
- Mitiga el riesgo "destroy-then-create" del reemplazo de `host_bundle`; el reemplazo sigue requiriendo aprobación humana.

PLAN: READY — `.claude/plans/17-plan-drift.md`
