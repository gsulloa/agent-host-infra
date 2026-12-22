# Issue #20: activar la app de control en prod y corregir la clave KMS de su log group

## Handoff y estado

- Issue: https://github.com/gsulloa/agent-host-infra/issues/20 (leída completa con `gh issue view 20`).
- Plan: `.claude/plans/20-enable-control-app.md` (este archivo, sin commitear).
- Rama: `feat/20-enable-control-app`. Base: `main` (`f891fe4`). PR: pendiente.
- Rol: planner. Modelo: Claude `opus` (Claude Code, según MODELS.md). Etapa G1, ronda 0.
- Coder previsto: Claude `sonnet`. Reviewer: Claude `opus` (otro tier).
- Resultados previos: prod desplegado con `main` `f891fe4` (último apply: solo IAM del host + bundle). La app se integró en #12 desactivada. La revisión de #13 anotó que `alias/aws/logs` no es válido para CloudWatch Logs. #17/#19 añadieron `ignore_changes = [value, key_id]` en secretos y la checklist previa al apply (`docs/operations.md`). #18 (secretos en state) sigue abierta.
- Ninguna etapa de este plan opera AWS ni ejecuta Terraform mutante. Permitido al coder/reviewer: `terraform fmt`, `init -backend=false`, `validate`, `make check`/`make check-strict`. El apply, la carga de secretos y la aceptación manual los hace el usuario o el orquestador con autorización expresa, **fuera** de este pipeline.

## Alcance

1. `modules/control_app/main.tf`: el log group usa `kms_key_id = var.kms_key_arn` (CMK) en vez de `"alias/aws/logs"`.
2. `envs/prod/terraform.tfvars`: `enable_control_app = true`.
3. Revisión del módulo para un primer apply real (resultado abajo; no requiere más cambios de código).
4. Tests estáticos: log groups con CMK, cobertura de la key policy, prod habilitado.
5. Documentación: `docs/control-app.md` (procedimiento de activación, carga de secretos sin imprimirlos, URL, vinculación, instalación iOS/Android, aceptación manual incluida la verificación del Deny del host), `modules/control_app/README.md` y una línea en `docs/operations.md`.

## Adenda del orquestador (G2)

- PWA: `lambda/control/static/app.js` recorta espacios y saltos de línea al inicio y al fin del token antes de enviarlo en el login (solo `trim()`); el servidor sigue comparando exacto en tiempo constante (`auth.check_token`, sin cambios).
- Como cambia un estático, `APP_VERSION` sube de `"2"` a `"3"` de forma consistente en `lambda/control/app.py`, `lambda/control/static/sw.js` (`CACHE = "ah-v3"`) y el test existente que los compara.
- Test nuevo en `tests/static/control-app.bats`: el login recorta el token (comprobación estática y ejecución con node si está disponible) y el servidor no recorta.
- Commit propio: `fix(control): trim the pasted token in the login`.

## Exclusiones

- El apply, `put-parameter` y la aceptación manual (lo hace el usuario/orquestador autorizado).
- Secretos en el state (`value_wo`, etc.): #18.
- Retirar `kms:CreateGrant` del rol de control: solo tras confirmarlo en la aceptación, en una PR posterior (ver Riesgos).
- Notificación SNS de la alarma `auth_failed`, recorte del token en la PWA, cambios en `bootstrap/`, `lambda/control/*`, `host/*`, `modules/host/*`, `modules/remote_start/*`, `modules/network/*`.
- No se toca la key policy ni ningún control de seguridad.

## Verificación de la CMK y la key policy (decisión: no se cambia bootstrap)

- Nombre real del log group: `name = "/aws/lambda/${var.name}-control"` (`modules/control_app/main.tf:21`). `envs/prod` pasa `name = var.name`; `envs/prod/terraform.tfvars` fija `name = "agent-host"` → **`/aws/lambda/agent-host-control`**. Coincide con `local.function_name = "${var.name}-control"`, así que Lambda escribe en ese mismo grupo.
- Key policy (`bootstrap/main.tf`, statement `EncryptProjectLogs`): principal `logs.${var.region}.amazonaws.com`, acciones `Encrypt/Decrypt/ReEncrypt*/GenerateDataKey*/DescribeKey`, condición `ArnLike kms:EncryptionContext:aws:logs:arn` = `arn:aws:logs:${region}:${account}:log-group:/aws/lambda/${var.name}-*` y `.../log-group:/agent-host/*`. Bootstrap `var.name` default `"agent-host"`, `var.region` default `us-east-1` = prod.
- El contexto de cifrado que CloudWatch Logs usa es el ARN del log group **sin** sufijo `:*` (`arn:aws:logs:us-east-1:<account>:log-group:/aws/lambda/agent-host-control`), que casa con `.../log-group:/aws/lambda/agent-host-*` por `ArnLike`. Cubierto.
- Evidencia de que la policy está desplegada: el statement entró en #13 (`70855f6`, único cambio posterior de `bootstrap/main.tf`) y prod ya tiene dos log groups con la CMK y los mismos patrones (`/aws/lambda/agent-host-heartbeat-stop`, `/agent-host/agent-host`) más `/aws/lambda/agent-host-start` (`modules/remote_start/main.tf:79`). Con el apply de f891fe4 eso funciona, luego la policy viva cubre `/aws/lambda/agent-host-*`. Aun así, la checklist previa incluye una verificación read-only (paso P2).
- `var.kms_key_arn` = `data.aws_kms_alias.agent_host.target_key_arn` (ARN de la clave, no alias), que es lo que `kms_key_id` de `aws_cloudwatch_log_group` necesita.
- Conclusión: **no hay cambio en bootstrap** ni orden bootstrap→prod. Tampoco se cambia el nombre.

## Revisión del módulo para el primer apply real

| Punto | Estado | Acción |
| --- | --- | --- |
| Log group | `alias/aws/logs` falla (`InvalidParameterException`/AccessDenied) | Cambiar a `var.kms_key_arn` |
| Orden Lambda/log group | `depends_on = [aws_cloudwatch_log_group.control, aws_iam_role_policy.control]` → el grupo (cifrado) existe antes de la primera invocación; Lambda nunca lo autocrea sin CMK | Ninguna |
| Propagación IAM del rol nuevo | El provider reintenta `InvalidParameterValueException` de rol no asumible al crear la Lambda; `remote_start` siguió el mismo patrón y se desplegó | Ninguna; si falla por timing, re-ejecutar plan+apply (solo creaciones pendientes) |
| Env cifrado con CMK | `kms_key_arn = var.kms_key_arn`; el rol tiene `kms:Decrypt` con `ViaService lambda.<region>`; el grant lo crea Lambda con permisos del despliegue (admin) | Ninguna |
| Function URL pública | `authorization_type = "NONE"`, `invoke_mode = "BUFFERED"`, sin `cors`; dos permisos: `lambda:InvokeFunctionUrl` con `function_url_auth_type = "NONE"` y `lambda:InvokeFunction` con `invoked_via_function_url = true` (requisito actual de AWS para URLs públicas; soportado por `hashicorp/aws` 6.74.0 del lock, mismo patrón que `remote_start`, ya desplegado) | Ninguna |
| Concurrencia reservada | `paused ? 0 : 2`. Ya reservan 1 `agent-host-start` y 1 `agent-host-heartbeat-stop` → total 4. AWS exige dejar sin reservar el mínimo de la cuenta (100 con el límite estándar de 1000). Que las dos reservas actuales existan descarta una cuenta con límite 10 | Verificación read-only P3; corregir el texto de docs ("agent-host-start already reserves 1" → ambas) |
| `prevent_destroy` | Lambda, Function URL, `token`, `session_key` (ssm.tf) | Ninguna. No se añade a rol/documentos/log group: son recreables y sin datos; añadirlo solo endurecería el desmontaje |
| `ignore_changes` secretos | `[value, key_id]` (#19) → tras `put-parameter` no hay drift | Ninguna |
| Data sources | `aws_caller_identity` (siempre resuelve), `archive_file.control` (escribe `modules/control_app/.terraform/agent-host-control.zip`, gitignored por `.terraform/`; crea el directorio), `aws_iam_policy_document` (locales). Ninguno consulta recursos que aún no existan | Ninguna |
| Nombres que pueden colisionar | Rol `agent-host-control`, función `agent-host-control`, log group `/aws/lambda/agent-host-control`, documentos `agent-host-Remote{Status,Hold,Stop}`, parámetros `/agent-host/control/{token,session_key}`, filtro/alarma `agent-host-control-auth-failed` | Verificación read-only P4 de inexistencia; si alguno existe, **no aplicar** (requiere decisión humana: import) |
| Outputs | `control_app_url` sensitive (módulo y raíz); `control_app_token_param`/`_session_key_param` son nombres, no valores; `function_arn`/`function_name` no se exponen en la raíz | Ninguna |
| Host | La política Deny ya está desplegada (último apply); el bundle con `agent-host-remote` ya publicado | El plan no debe tocar `module.host` |
| SG/red | Ni ingress ni cambios de red; la Lambda no va en VPC | Ninguna |

## Plan esperado (lista exacta)

Con `TF_VAR_alert_email` configurado y la checklist de `docs/operations.md` cumplida, `terraform -chdir=envs/prod plan` debe mostrar **`Plan: 14 to add, 0 to change, 0 to destroy.`** y solo estas creaciones:

1. `module.control_app[0].aws_iam_role.control`
2. `module.control_app[0].aws_iam_role_policy.control`
3. `module.control_app[0].aws_cloudwatch_log_group.control` (con `kms_key_id` = ARN de la CMK, `retention_in_days = 14`)
4. `module.control_app[0].aws_lambda_function.control` (`reserved_concurrent_executions = 2`)
5. `module.control_app[0].aws_lambda_function_url.control`
6. `module.control_app[0].aws_lambda_permission.url`
7. `module.control_app[0].aws_lambda_permission.url_invoke`
8. `module.control_app[0].aws_ssm_parameter.token` (valor `REPLACE_ME`, sensitive)
9. `module.control_app[0].aws_ssm_parameter.session_key` (valor `REPLACE_ME`, sensitive)
10. `module.control_app[0].aws_ssm_document.remote_status`
11. `module.control_app[0].aws_ssm_document.remote_hold`
12. `module.control_app[0].aws_ssm_document.remote_stop`
13. `module.control_app[0].aws_cloudwatch_log_metric_filter.auth_failed`
14. `module.control_app[0].aws_cloudwatch_metric_alarm.auth_failed`

Outputs: `control_app_url` (sensitive), `control_app_token_param`, `control_app_session_key_param` pasan de `null` a valor. Cualquier update/replace/destroy (en especial en `module.host`, `aws_s3_object.host_bundle`, secretos o alertas) bloquea el apply. Como el plan se genera **antes** de cargar secretos, el archivo de plan solo contiene `REPLACE_ME`.

## Archivos y pasos

### 1. `modules/control_app/main.tf`

```hcl
resource "aws_cloudwatch_log_group" "control" {
  #checkov:skip=CKV_AWS_338:14-day retention is an intentional cost control
  name              = "/aws/lambda/${var.name}-control"
  retention_in_days = 14
  kms_key_id        = var.kms_key_arn
  tags              = var.tags
}
```

Nada más en el archivo. Si se quiere un comentario, una línea: `# The bootstrap CMK policy allows CloudWatch Logs for /aws/lambda/<name>-*.`

### 2. `modules/control_app/variables.tf`

Actualizar solo la descripción de `kms_key_arn`: `"KMS key that encrypts the secrets, the Lambda environment and the log group."`

### 3. `envs/prod/terraform.tfvars`

`enable_control_app         = true` (mantener alineación). No añadir `control_app_paused` ni otras variables (defaults: paused false, 30 días, 12 h). `envs/prod/variables.tf` mantiene `default = false` (el módulo sigue opt-in fuera de prod).

### 4. `tests/static/control-app.bats`

- Reemplazar `@test "control app is off by default"` por `@test "control app is opt-in by default and enabled in prod"`:
  - `awk` sobre `variable "enable_control_app"` contiene `default     = false`;
  - `grep -qE '^enable_control_app *= *true' envs/prod/terraform.tfvars`;
  - `run grep -qE '^control_app_paused *= *true' envs/prod/terraform.tfvars` → `status -eq 1`.
- Nuevo `@test "control log group uses the CMK covered by the bootstrap key policy"`:
  - `block=$(awk '/resource "aws_cloudwatch_log_group" "control"/,/^}/' modules/control_app/main.tf)`; `[[ "$block" == *'kms_key_id        = var.kms_key_arn'* ]]` (o regex tolerante a espacios con `grep -E 'kms_key_id *= *var.kms_key_arn'` sobre `$block`); `[[ "$block" == *'name              = "/aws/lambda/${var.name}-control"'* ]]` (mismo criterio).
  - `grep -q 'log-group:/aws/lambda/${var.name}-\*' bootstrap/main.tf` (escapar `$` y `*` según corresponda: usar `grep -F 'log-group:/aws/lambda/${var.name}-*'`).
  - El nombre base coincide: `grep -qE '^name *= *"agent-host"' envs/prod/terraform.tfvars` y el bloque `variable "name"` de `bootstrap/variables.tf` contiene `default     = "agent-host"`.
- Nuevo `@test "no CloudWatch log group uses the AWS-managed logs alias"` (todos los módulos):
  - `run grep -rn 'alias/aws/logs' modules envs --include='*.tf' --exclude-dir=.terraform` → `status -eq 1`;
  - número de `resource "aws_cloudwatch_log_group"` en `modules/*/*.tf` igual al número de líneas `kms_key_id *= *var.kms_key_arn` dentro de esos bloques (implementar con `awk` que, dentro de un bloque `aws_cloudwatch_log_group`, cuente `kms_key_id = var.kms_key_arn`; hoy 4 y 4). No contar `compute.tf`/`storage.tf`/`bundle.tf`.
- Nuevo `@test "activation docs never print or inline secrets"` (`docs/control-app.md`):
  - `run grep -nE -- '--value "\$\(openssl' docs/control-app.md` → `status -eq 1`;
  - `grep -q 'length(Parameter.Value)' docs/control-app.md`;
  - `grep -q 'file:///dev/stdin' docs/control-app.md`;
  - `grep -q 'DenyControlAppSecrets' docs/control-app.md` o la frase del paso de verificación del Deny (elegir una cadena estable del texto).
- Los tests existentes (`prevent_destroy >= 2`, `invoked_via_function_url`, secretos) se mantienen sin cambios.

### 5. `docs/control-app.md` (en inglés, como el resto de `docs/`)

- **Architecture:** indicar `log group /aws/lambda/<name>-control (14 days, CMK alias/agent-host)` y "concurrency 2 (reserved)".
- **Activation:** reemplazar la sección completa por "Activation (human, authorized deployment)" con este contenido:
  - Intro: prod enables the module in `terraform.tfvars` (#20); the module variable default stays `false`. The apply and the secrets are done by the user or by the orchestrator with explicit authorization; follow `docs/operations.md` "Pre-apply checklist" as well.
  - **P1. Account:** `aws sts get-caller-identity` (do not paste the output).
  - **P2. Key policy (read-only):**
    ```sh
    key_arn=$(aws kms describe-key --key-id alias/agent-host --query KeyMetadata.Arn --output text)
    aws kms get-key-policy --key-id "$key_arn" --policy-name default --query Policy --output text |
      jq '.Statement[] | select(.Sid == "EncryptProjectLogs") | .Condition'
    ```
    Must list `.../log-group:/aws/lambda/agent-host-*`. If missing, stop: bootstrap must be applied first (human).
  - **P3. Concurrency quota:** `aws lambda get-account-settings --query 'AccountLimit.[ConcurrentExecutions,UnreservedConcurrentExecutions]' --output text`. `agent-host-start` and `agent-host-heartbeat-stop` reserve 1 each; the app reserves 2 more. `UnreservedConcurrentExecutions - 2` must stay at or above the account minimum (100 with the standard 1000 limit); otherwise request a quota increase first.
  - **P4. No name collisions (each must be empty or NotFound):**
    ```sh
    aws lambda get-function --function-name agent-host-control        # ResourceNotFoundException
    aws iam get-role --role-name agent-host-control                   # NoSuchEntity
    aws logs describe-log-groups --log-group-name-prefix /aws/lambda/agent-host-control \
      --query 'logGroups[].logGroupName' --output text                # empty
    aws ssm describe-parameters --parameter-filters Key=Name,Option=BeginsWith,Values=/agent-host/control \
      --query 'Parameters[].Name' --output text                       # empty
    aws ssm list-documents --filters Key=Owner,Values=Self \
      --query "DocumentIdentifiers[?starts_with(Name, 'agent-host-Remote')].Name" --output text  # empty
    ```
    If anything exists, do not apply; importing is a human decision.
  - **P5. Plan:** `export TF_VAR_alert_email=...`; `terraform -chdir=envs/prod plan -out=prod.tfplan`. Expected exactly `Plan: 14 to add, 0 to change, 0 to destroy.`, all under `module.control_app[0]` (list the 14 addresses). Any update, replace or destroy blocks the apply.
  - **P6. Apply:** `terraform -chdir=envs/prod apply prod.tfplan`, then `rm envs/prod/prod.tfplan`. The parameters are created as `REPLACE_ME`; until step 7 nobody can log in.
  - **7. Set the secrets without printing them.** Explain: the values are generated locally, sent through stdin (no secret in argv, shell history or terminal), and only the new version number is printed. `openssl rand -hex 32` gives 64 hex characters, above the 32-character minimum the Lambda requires (`secret_usable`), never `REPLACE_ME`, and without whitespace (the login compares the token byte for byte).
    ```sh
    put_control_secret() {
      local value
      value=$(openssl rand -hex 32)
      printf '{"Name":"%s","Type":"SecureString","KeyId":"alias/agent-host","Overwrite":true,"Value":"%s"}' \
        "$1" "$value" |
        aws ssm put-parameter --cli-input-json file:///dev/stdin --query Version --output text
      unset value
    }
    put_control_secret /agent-host/control/token
    put_control_secret /agent-host/control/session_key
    unset -f put_control_secret
    ```
    Nota para el coder: `printf` es builtin en bash y zsh (no aparece en `ps`). No usar `set -x`. Mantener `--key-id`/`KeyId` `alias/agent-host` (nunca `alias/aws/ssm`).
  - **8. Verify without revealing:**
    ```sh
    for p in token session_key; do
      aws ssm get-parameter --with-decryption --name "/agent-host/control/$p" \
        --query 'length(Parameter.Value)' --output text      # 64
    done
    aws ssm describe-parameters --parameter-filters Key=Name,Option=BeginsWith,Values=/agent-host/control/ \
      --query 'Parameters[].[Name,KeyId,Version]' --output table   # KeyId alias/agent-host, Version 2
    ```
    Note: after the next refresh Terraform stores the decrypted values in the (CMK-encrypted) state; tracked in #18. `ignore_changes` keeps Terraform from rewriting them.
  - **9. Host bundle:** `agent-host-remote` is already published; if the app reports `update_pending`, run `make provision`.
  - **10. URL:** `terraform -chdir=envs/prod output -raw control_app_url`. It is not a credential (the handler requires a session), but it is a sensitive output: do not paste it in issues, PRs or chats. Send it to the phone through a private channel (AirDrop, Universal Clipboard, or type it). Optional: `qrencode -t ansiutf8` for the URL only, never for the token.
- **Link and install:** mantener iOS/Android y añadir cómo pasar el token:
  - macOS + iPhone with Universal Clipboard: `aws ssm get-parameter --with-decryption --name /agent-host/control/token --query Parameter.Value --output text | tr -d '\n' | pbcopy`, paste it in the app's token field, then clear the clipboard with `pbcopy </dev/null`.
  - Android or no Universal Clipboard: copy it into your password manager from the same pipe (never chat, email, notes, screenshots or QR) and paste it from there on the phone.
  - iOS: link inside the home-screen app (separate cookie store), not in Safari. Android: Chrome → "Install app", open it and link.
- **Manual acceptance (human, after an authorized deployment)** — nueva sección con checklist (evidencia sin URL, token, cookies ni account ID):
  - [ ] The plan matched the 14 creations; after apply, `terraform plan` shows `No changes` (secrets do not drift thanks to `ignore_changes`).
  - [ ] Log group encrypted with the CMK: `aws logs describe-log-groups --log-group-name-prefix /aws/lambda/agent-host-control --query 'logGroups[].kmsKeyId' --output text` equals the CMK ARN; first invocations write log lines there.
  - [ ] Both secrets have length 64 and `KeyId` `alias/agent-host`.
  - [ ] Without a session, `curl -s -o /dev/null -w '%{http_code}' "$URL/api/status"` (URL in a shell variable, not printed) returns `401`; a wrong token returns `401` and logs `auth_failed`; `index.html` loads (`200`).
  - [ ] iOS: "Add to Home Screen" opens standalone with the icon; links; still linked after closing and reopening. Android: "Install app", standalone, maskable icon correct, links and persists.
  - [ ] From `stopped`, Start reaches "Ready" with uptime and cost. Record whether the start worked; `agent-host-start` starts the same instance without `kms:CreateGrant`, so if it works here too, open a follow-up to remove `StartEncryptedVolumes`.
  - [ ] Hold 1 h sets the hold (status `reason = hold`); clearing it removes it. Pin on/off changes the `IdleShutdown` tag and is reflected on the next tick (confirm the cost dialog).
  - [ ] Graceful stop runs pre-stop and reaches `stopped`; the forced stop works when SSM does not answer.
  - [ ] Polling the app does not keep the host up: with the app open and no runtime activity the idle watcher still stops the host.
  - [ ] Kill switch (optional): `control_app_paused = true` → plan shows only an in-place update of `reserved_concurrent_executions` → URL answers `429`; revert to `false`.
  - [ ] **Host Deny.** From a host shell (`make ssh` or `make connect`, which uses the instance role), each command must fail with `AccessDeniedException` and never print a value:
    ```sh
    aws ssm get-parameter --name /agent-host/control/token --with-decryption --query Parameter.Name
    aws ssm get-parameter --name /agent-host/control/session_key --query Parameter.Name
    aws ssm get-parameters --names /agent-host/control/token --query 'Parameters[].Name'
    aws ssm get-parameter-history --name /agent-host/control/token --query 'Parameters[].Name'
    aws ssm get-parameters-by-path --path /agent-host/control --recursive --query 'Parameters[].Name'
    aws ssm get-parameters-by-path --path /agent-host --recursive --query 'Parameters[].Name'
    ```
    KMS deny (the effective control for recursive reads from `/`): `aws ssm get-parameters-by-path --path / --recursive --with-decryption --query "Parameters[?starts_with(Name, '/agent-host/control')].Name" --output text` must fail (access denied on decrypt) or return nothing; it must never list a control parameter. Control check that the host still works: `aws ssm get-parameters-by-path --path /agent-host/common --recursive --with-decryption --query 'length(Parameters)'` returns a number (no values printed). Use `--region us-east-1` if the host CLI has no default region.
  - [ ] Revocation drill (optional): put `REPLACE_ME` in the token with the same stdin method → new links fail; rotate `session_key` → the phone is logged out within 5 minutes; then set fresh values and relink.
- **Cost:** mantener; aclarar que la CMK ya existe (sin costo de clave adicional; llamadas KMS de logs/SSM/Lambda despreciables).
- **Troubleshooting:** añadir fila: `Apply fails creating the log group with AccessDeniedException on KMS` → key policy without the `/aws/lambda/<name>-*` pattern; apply bootstrap first (human). Y fila: `401 with a pasted token` → trailing space/newline in the pasted token.
- Resto (Rotation, Residual risks, Teardown) sin cambios salvo corregir la mención de concurrencia.

### 6. `modules/control_app/README.md`

`log group (14 days)` → `log group (14 days, encrypted with the CMK)`.

### 7. `docs/operations.md`

En `## Secrets` (línea ~96): "With `enable_control_app` (enabled in prod) it also creates `/agent-host/control/*` placeholders; set them as described in `docs/control-app.md`, which avoids printing the values." Sin otros cambios.

### Orden de commits (rama `feat/20-enable-control-app`)

Mensajes en inglés; atribución según indique el orquestador (remoto `gsulloa`, no `in-ventures`). Cada commit con `make check` verde.

1. `fix(control_app): encrypt the log group with the project CMK` (pasos 1, 2, tests de CMK/alias).
2. `feat: enable the control app in prod` (paso 3 y test de opt-in/prod).
3. `docs: control app activation, secret loading and acceptance` (pasos 5–7 y test de docs).

## Pruebas

- `make check` (coder) y `make check-strict` (reviewer y orquestador): `terraform fmt -check`, `init -backend=false` + `validate` en todos los roots/módulos (incluido `envs/prod`), tflint, trivy, checkov (el log group pasa CKV_AWS_158 con CMK; no añadir skips nuevos), shellcheck/shfmt, `bats -r tests`, gitleaks.
- Si trivy/checkov reportan algo nuevo, corregir la causa; no añadir `skip`/`ignore` para el log group.
- `git diff main --stat`: solo `modules/control_app/main.tf`, `modules/control_app/variables.tf`, `modules/control_app/README.md`, `envs/prod/terraform.tfvars`, `tests/static/control-app.bats`, `docs/control-app.md`, `docs/operations.md`, y este plan si el orquestador lo incluye. Sin `.terraform/`, zips, state, tfplan, `__pycache__`.

## Criterios de aceptación

### Locales (G2/G3 sobre el HEAD de la PR)

- [ ] `aws_cloudwatch_log_group.control` usa `kms_key_id = var.kms_key_arn`; no queda `alias/aws/logs` en `modules/` ni `envs/`; los 4 log groups del repo usan la CMK.
- [ ] El nombre del log group es `/aws/lambda/${var.name}-control`, con `name = "agent-host"` en prod y bootstrap, cubierto por `log-group:/aws/lambda/${var.name}-*` en la key policy; `bootstrap/` sin cambios.
- [ ] `enable_control_app = true` en `envs/prod/terraform.tfvars`; default de la variable sigue `false`; `control_app_paused` no forzado a `true`.
- [ ] Ningún otro cambio de Terraform (IAM, URL, permisos, concurrencia, `prevent_destroy`, secretos) respecto de `main`.
- [ ] `docs/control-app.md` incluye: checklist previa P1–P6, lista exacta de 14 creaciones, carga de secretos por stdin sin imprimirlos, verificación por longitud, URL con `output -raw`, vinculación iOS/Android, aceptación manual con la verificación del Deny del host, troubleshooting de KMS y concurrencia corregida.
- [ ] Tests nuevos/ajustados en `tests/static/control-app.bats` pasan.
- [ ] `make check-strict` verde.

### Manuales (fuera del pipeline, tras despliegue autorizado)

- [ ] Los de la sección "Manual acceptance" del doc. Registrar resultado de `kms:CreateGrant` para un follow-up.

## IAM, SG y secretos (blast radius)

- **IAM nuevo:** rol `agent-host-control` (solo asumible por `lambda.amazonaws.com`) con: `ec2:StartInstances/StopInstances` sobre **una** instancia; `ec2:CreateTags` solo `IdleShutdown ∈ {enabled, disabled}` en esa instancia; `ssm:SendCommand` solo sobre la instancia y los 3 documentos fijos (sin `AWS-RunShellScript`); `ssm:GetParameter` sobre sus 2 parámetros; `kms:Decrypt` sobre la CMK solo vía SSM o Lambda; `kms:CreateGrant` sobre la CMK solo para recursos AWS vía EC2; logs solo en su grupo. `ec2:DescribeInstances`, `ssm:DescribeInstanceInformation`, `ssm:GetCommandInvocation` en `*` (sin soporte de recurso; residual: un Lambda comprometido podría leer resultados de otros comandos de la cuenta). Sin `TerminateInstances`, `DeleteTags`, `PutParameter`, `iam:*`.
- **Superficie pública:** Function URL `NONE` invocable por cualquiera; protegida por token de vinculación + cookie HMAC, cabeceras same-origin en mutaciones, retardo en fallos, alarma de 10 fallos/5 min (sin notificación), concurrencia 2 que acota abuso y costo. Peor impacto con credenciales robadas: encender/apagar/hold/pin del host (costo: pin ≈ $1,97/día).
- **CMK:** no cambia la key policy. El log group nuevo solo amplía el uso efectivo de un patrón ya concedido a CloudWatch Logs.
- **SG/red:** sin cambios; sin ingress, NAT, EIP, VPC para la Lambda.
- **Secretos:** dos SecureString nuevos con CMK, creados como `REPLACE_ME` y cargados fuera de banda sin pasar por repo, tfvars, plan, argv ni terminal. El host los tiene denegados (GetParameter*, rutas padre, `kms:Decrypt` por `PARAMETER_ARN`). Riesgo residual aceptado y rastreado en #18: tras el primer refresh posterior a la carga, el state remoto (S3 cifrado con la CMK, acceso solo administradores) contiene los valores reales; cualquier `prod.tfplan` posterior también, por eso se borra tras aplicar.

## Costos y apagado

| Concepto | Mensual estimado |
| --- | --- |
| Lambda arm64 256 MB, Function URL | ≈ $0,00–0,01 (sin costo de URL) |
| SSM documentos, Run Command en instancia administrada, 2 parámetros standard | $0 |
| KMS: CMK existente, llamadas de Logs/SSM/Lambda | ≈ $0,00x (sin costo de clave adicional) |
| CloudWatch Logs 14 días (~5 MB) | ≈ $0,01 |
| Alarma `auth_failed` | $0,10 |
| Métrica del metric filter | $0 sin fallos; ≤ $0,30 con fallos |
| **Total** | **≈ $0,10–0,45/mes** |
| Peor caso de abuso (concurrencia 2 saturada todo el mes) | ≈ $20–25/mes, visible en alarma y budget; corte con `control_app_paused = true` |

- Nada queda encendido: la Lambda cuesta $0 sin uso. El polling y los comandos SSM no cuentan como actividad del watcher. Solo hold (≤ 12 h, acotado por max uptime) y pin (indefinido) alargan el uptime; la UI lo advierte.
- Pausa inmediata in-place: `control_app_paused = true` → `429`. Revocación sin apply: `REPLACE_ME` en el token + rotar `session_key`.
- Desmontaje: `enable_control_app = false` choca con `prevent_destroy` (Lambda, URL, secretos) y requiere intervención humana; no es rollback automático. El host no depende de la app.

## Riesgos y mitigaciones

- **Colisión de nombres** (recurso creado a mano antes): P4 read-only; si existe, no aplicar.
- **Cuota de concurrencia:** P3; el apply fallaría al crear la Lambda (sin efectos sobre otros recursos; quedarían creaciones parciales que un nuevo plan completa).
- **Apply parcial** (p. ej. Lambda falla por propagación IAM): los recursos creados quedan en state; repetir plan → debe mostrar solo las creaciones faltantes, sin replace.
- **Token con espacios/saltos:** `check_token` compara exacto y la PWA no recorta; el método por stdin y `tr -d '\n'` lo evitan; documentado en troubleshooting.
- **`kms:CreateGrant` posiblemente innecesario:** `remote_start` arranca la misma instancia sin él; confirmar en aceptación y retirar en follow-up (menor privilegio).
- **Secretos en state:** #18.

## Rollout y rollback

Rollout (humano/orquestador autorizado, después del merge): P1–P4 → plan (14 creaciones) → apply → secretos (paso 7–8) → URL → vincular e instalar → aceptación manual.

Rollback: `control_app_paused = true` (in-place) y/o `REPLACE_ME` en el token; revertir esta PR no destruye nada por sí solo (el plan chocaría con `prevent_destroy`): retirar recursos requiere intervención humana.
