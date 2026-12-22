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
- Lifecycle del bucket de state (#48): las versiones no actuales del state
  expiran a los `state_noncurrent_version_days` días (default 30, entero entre
  7 y 90) desde que se reemplazan; también se eliminan los marcadores de
  borrado sin versiones detrás (por ejemplo, del `.tflock`) y los multipart
  incompletos a los 7 días. La versión actual nunca expira; el versionado,
  el cifrado y `prevent_destroy` no cambian.
  Equilibrio: más días amplían la ventana para recuperar un state anterior
  tras un apply erróneo; menos días acortan la vida de states antiguos, que
  pueden conservar secretos ya revocados de antes de #18. Para borrarlos de
  inmediato tras una rotación, sigue el paso 6 del
  [runbook de migración](../docs/operations.md#migrate-secrets-out-of-the-terraform-state-18-human).

### Orden de apply con envs/prod

Bootstrap primero (solo update in-place de `aws_kms_key.agent_host`) y luego
`envs/prod`. Con el orden inverso el host sigue publicando, pero las alarmas y la
regla de EventBridge no entregan hasta aplicar bootstrap.

### Apply del lifecycle del state (#48)

Solo bootstrap; `envs/prod` no cambia. El plan esperado es
`1 to add, 0 to change, 0 to destroy` con
`aws_s3_bucket_lifecycle_configuration.state` como único recurso nuevo. Si
aparece cualquier otro cambio que no explique una PR mergeada, o un
`destroy`/`replace`, no apliques. Tras el apply, S3 empieza a expirar en uno o
dos días las versiones no actuales que ya superan los N días (incluidas las
anteriores a #18): esa purga es irreversible, así que si necesitas conservar
alguna versión, descárgala antes a un lugar privado (trátala como sensible).
Verificación de solo lectura desde `bootstrap/`:

```sh
aws s3api get-bucket-lifecycle-configuration --bucket "$(terraform output -raw state_bucket)"
aws s3api get-bucket-versioning --bucket "$(terraform output -raw state_bucket)"
```

Debe mostrar las tres reglas con `"Status": "Enabled"` y el versionado en
`"Status": "Enabled"`.

## Notas

- `terraform.tfvars` de bootstrap no contiene secretos.
- No subas `backend.hcl`, state, `.terraform/` ni `crash.log`.
- Los nombres de buckets usan el account id para evitar colisiones globales.
