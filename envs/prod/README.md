# envs/prod

Entorno único de producción: una VM bajo demanda con VPC dedicada, EBS de datos,
SSM, observabilidad y (más adelante) remote start. Los valores por defecto no
son secretos y viven en `terraform.tfvars`.

## Orden de operación

1. Revisa/aplica `bootstrap/` durante un despliegue autorizado y genera el backend:

   ```sh
   (cd bootstrap && terraform output -raw backend_hcl) > envs/prod/backend.hcl
   ```

   `backend.hcl` está gitignoreado. `backend.tf` usa `backend "s3" {}` y
   `-backend-config=backend.hcl`; el locking usa `use_lockfile` (sin DynamoDB).

2. Inicializa el entorno:

   ```sh
   cd envs/prod
   terraform init -backend-config=backend.hcl
   ```

3. Carga los secretos fuera del repo. Terraform no crea ni gestiona los SecureString (el refresh guardaría el valor
   descifrado en el state, #18); el humano los crea y la lista sale de
   `terraform output -json secret_parameter_names`. Define una vez en tu shell el helper
   `put_agent_secret` de [docs/operations.md](../../docs/operations.md#secrets)
   (archivo temporal privado; el valor no pasa por argv, el historial ni la
   terminal) y ejecuta:

   ```sh
   put_agent_secret /agent-host/common/gh_token
   ```

   Rutas: `/agent-host/common/{gh_token,claude_code_oauth_token,anthropic_api_key,openai_api_key}`,
   `/agent-host/runtime/<runtime>/<secret>` y `/agent-host/remote-start/token`.

4. Revisa y aplica durante el despliegue expresamente autorizado.

   Pasa `alert_email` sin commitearlo:

   - `export TF_VAR_alert_email='<email>'` antes de `terraform plan`/`make plan`, o
   - `envs/prod/local.auto.tfvars` con `alert_email = "<email>"` (cubierto por
     `*.tfvars` en `.gitignore`; comprobar con
     `git check-ignore -v envs/prod/local.auto.tfvars`).
   - Nunca en `terraform.tfvars`. Si se omite, el `check`
     `alert_email_configured` avisa y el plan borra la suscripción SNS y las
     notificaciones del budget: no aplicar.

   ```sh
   terraform plan -out=prod.tfplan
   terraform apply prod.tfplan
   ```

   Aplica pronto y no rotes secretos entre plan y apply. Borra `prod.tfplan`
   después (`*.tfplan` está ignorado; el archivo contiene valores del state).

   El plan no reemplaza la instancia detenida porque `associate_public_ip_address`
   está en `ignore_changes`, y los SecureString secretos no los gestiona Terraform.

   **Checklist previa al apply** (todas deben cumplirse; si no, no aplicar):

   1. Cuenta/perfil verificados (`aws sts get-caller-identity`), sin pegar el ID
      en PR/issues.
   2. Instancia: anota si está `running` o `stopped`; el plan no debe mostrar
      cambios en `module.host.aws_instance.host` en ninguno de los dos estados.
   3. Secretos: ningún `aws_ssm_parameter` SecureString en el plan ni bloque
      `removed` con `destroy = true`. Solo la migración única de #18 muestra
      las 8 instancias antiguas como "will no longer be managed by Terraform"
      (olvido, no destrucción). Comprobación read-only de la clave:

      ```sh
      aws ssm describe-parameters \
        --parameter-filters Key=Name,Option=BeginsWith,Values=/agent-host/ \
        --query "Parameters[?Type=='SecureString'].[Name,KeyId]" --output table
      ```

      Cada `KeyId` es `alias/agent-host` o el ARN de la CMK de ese alias, nunca
      `alias/aws/ssm`.
   4. Alertas: sin warning de `alert_email_configured`; nada destruye
      `aws_sns_topic_subscription.email[0]` ni quita `notification` de
      `aws_budgets_budget.monthly`.
   5. Resto: solo cambios explicados por PRs mergeadas. El reemplazo de
      `aws_s3_object.host_bundle` (crea el objeto nuevo antes de borrar el viejo)
      es el único esperable y necesita aprobación humana explícita; cualquier
      otro destroy/replace bloquea el apply.
   6. No compartas la salida del plan sin redactar ID de cuenta, ARNs y emails.

   Planner/coder/reviewer no ejecutan Terraform mutante. Un colaborador general
   o el orquestador pueden desplegar si el usuario lo solicita explícitamente,
   con cuenta/perfil verificados. No aplicar eliminaciones ni reemplazos;
   destruir y reescribir state requieren intervención humana.

5. Consulta outputs:

   ```sh
   terraform output
   terraform output -raw ssm_session_command
   ```

## Contrato del entorno

- El manifest del runtime se lee desde `host/runtimes/<runtime>/manifest.env` y
  se parsea en `locals` (sin nombres de runtime en `modules/`).
- La AMI Ubuntu 24.04 se resuelve por SSM según `arch`.
- `enable_cpu_idle_safety` queda en `false` por defecto: la alarma de CPU baja
  puede apagar un agente que espera al LLM.
- `enable_tailscale` está documentado pero no implementado; el `check` falla si
  se intenta activar.
- `enable_remote_start` crea el Lambda, su Function URL y el token
  `/agent-host/remote-start/token`; ver [../../docs/remote-start.md](../../docs/remote-start.md).

## Costos

On-demand, sin NAT, sin EIP, sin VPC endpoints. La IP pública existe solo con la
instancia encendida. Presupuesto mensual `agent-host-monthly` con avisos al 80 %
real y 100 % previsto. El estado apagado mantiene EBS y snapshots. Las alertas por email requieren `alert_email` en cada plan.

## Verificación

- Gate local: `make check` (y `make check-strict` cuando las herramientas estén).
- `terraform fmt -check -recursive` y `terraform validate` si `terraform` está
  instalado.
- Criterios que requieren AWS real (apply, nmap, tiempos de apagado, SNS,
  pairing) los valida el humano.
