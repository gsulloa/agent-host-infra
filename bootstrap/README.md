# Bootstrap

Crea la raíz que debe existir **antes** del state remoto: bucket de state,
bucket de artifacts, CMK `alias/agent-host` y roles OIDC de GitHub para una
futura CI. El apply requiere revisión del plan y un despliegue expresamente
autorizado; no lo ejecutan planner, coder ni reviewer.

## Orden

1. Copia los valores de ejemplo y ajusta lo necesario (sin secretos):

   ```sh
   cp terraform.tfvars.example terraform.tfvars
   ```

2. Inicializa con state local (todavía no hay backend remoto):

   ```sh
   terraform init
   terraform plan
   ```

3. Revisa el plan y aplica como humano o mediante un colaborador autorizado:

   ```sh
   terraform apply
   ```

4. Genera `envs/prod/backend.hcl` a partir del output:

   ```sh
   terraform output -raw backend_hcl > ../envs/prod/backend.hcl
   ```

   `backend.hcl` está gitignoreado y no se commitea.

## OIDC existente

El provider OIDC de GitHub es global por cuenta. Si ya existe (por ejemplo, por
otro repo), pon `create_github_oidc_provider = false` y ejecuta `terraform
import` en vez de recrearlo:

```sh
terraform import aws_iam_openid_connect_provider.github \
  arn:aws:iam::<account-id>:oidc-provider/token.actions.githubusercontent.com
```

Los roles `agent-host-gha-{plan,apply,start}` se crean con su trust policy pero
sin permisos adjuntos: la CI no se habilita en esta issue y no se crea un rol
amplio sin uso. Al activar workflows, adjunta políticas acotadas por rol.

## Recursos y costo

- State y artifacts: versionado, SSE-KMS, public access block y TLS-only.
- CMK con rotación anual y `prevent_destroy`. Su key policy incluye
  `EncryptProjectLogs` y, desde #16, `AllowCloudWatchAlarmsViaSns` y
  `AllowEventBridgeRulesViaSns` (`Decrypt`/`GenerateDataKey*`), para que alarmas y reglas publiquen en el
  topic de alertas cifrado. El de CloudWatch va acotado por cuenta y por ARN
  `${name}-*`; el de EventBridge no lleva `Condition` porque AWS no soporta
  `aws:Source*` en la key policy para EventBridge hacia topics cifrados (la
  topic policy sí limita la publicación).
- Buckets y llave con `prevent_destroy`: para recrearlos hay que quitar la
  protección de forma explícita y revisada.
- Sin NAT, sin recursos siempre encendidos; el costo de S3/KMS es mínimo.

### Orden de apply con envs/prod

Bootstrap primero (solo update in-place de `aws_kms_key.agent_host`) y luego
`envs/prod`. Con el orden inverso el host sigue publicando, pero las alarmas y la
regla de EventBridge no entregan hasta aplicar bootstrap.

## Notas

- `terraform.tfvars` de bootstrap no contiene secretos.
- No subas `backend.hcl`, state, `.terraform/` ni `crash.log`.
- Los nombres de buckets usan el account id para evitar colisiones globales.
