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

3. Carga los secretos fuera del repo. Terraform crea parámetros SecureString con
   el placeholder `REPLACE_ME`; el humano los reemplaza con:

   ```sh
   aws ssm put-parameter --overwrite --name /agent-host/common/gh_token \
     --type SecureString --key-id alias/agent-host --value '<pat>'
   ```

   Rutas: `/agent-host/common/{gh_token,claude_code_oauth_token,anthropic_api_key,openai_api_key}`,
   `/agent-host/runtime/<runtime>/<secret>` y `/agent-host/remote-start/token`.

4. Revisa y aplica durante el despliegue expresamente autorizado:

   ```sh
   terraform plan
   terraform apply
   ```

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
real y 100 % previsto. El estado apagado mantiene EBS y snapshots.

## Verificación

- Gate local: `make check` (y `make check-strict` cuando las herramientas estén).
- `terraform fmt -check -recursive` y `terraform validate` si `terraform` está
  instalado.
- Criterios que requieren AWS real (apply, nmap, tiempos de apagado, SNS,
  pairing) los valida el humano.
