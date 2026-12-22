# modules/host

Infraestructura de una única VM efímera: compute, volumen de datos, IAM,
parámetros SSM, bundle y observabilidad. El core y los runtimes viven en
`host/` y se resuelven por variables; este módulo no contiene nombres de
runtime.

## Contrato

Entradas principales: `runtime`, `runtime_version` y `runtime_manifest` (map
parseado desde `manifest.env`). El módulo deriva `RUNTIME_LOCAL_PORTS` y
`RUNTIME_REQUIRED_SECRETS` del manifest; el resto de campos se publica en
`/agent-host/config/*`.

`host/cloud-init.yaml.tftpl` recibe estas variables desde `compute.tf`:

- `region`
- `host_name`
- `ssm_prefix` (`/agent-host`)
- `artifacts_bucket`
- `bundle_parameter_name` (`/agent-host/config/bundle_key`)
- `provision_entrypoint` (`/opt/agent-host/core/bin/agent-host-provision`)

Cloud-init es estable: no incluye lógica de runtime. El bundle se resuelve por
SSM en cada arranque y la key cambia sin recrear `user_data`.

## Cifrado y borrado

- Root y volumen de datos gp3 cifrados con la CMK `alias/agent-host`.
- El volumen de datos (`aws_ebs_volume.data_v2`, 30 GiB por defecto, mínimo 20) se adjunta en `/dev/sdg` y usa tag `Snapshot=daily`. El volumen original de 100 GiB se olvida con `removed { lifecycle { destroy = false } }` y se borra a mano tras la migración (#53, `docs/operations.md`).
- DLM toma snapshots diarios (03:00) con retención de 7 y los cifra con la
  misma CMK.
- `prevent_destroy` en instancia y volumen de datos; los parámetros secretos están fuera de Terraform.
- `disable_api_termination = true`; el humano lo desactiva antes de destruir.
- `instance_initiated_shutdown_behavior = "stop"`: el apagado desde el SO se
  convierte en `stopped`, no en `terminated`.

## IMDSv2

`http_tokens = "required"`, hop limit 1, endpoint habilitado y tags de instancia
habilitados. Los agentes pueden leer IMDS y las credenciales del instance
profile: se acepta el riesgo y se minimiza el rol.

## IAM (mínimo privilegio)

El rol de instancia permite solo:

- `AmazonSSMManagedInstanceCore` para Session Manager / Run Command.
- Lectura de parámetros bajo `/agent-host/*`.
- `kms:Decrypt` de la CMK vía SSM o S3.
- `s3:GetObject` sobre `<artifacts>/host-bundle/*`.
- `cloudwatch:PutMetricData` en el namespace `AgentHost`.
- `sns:Publish` al topic de alertas.
- `kms:GenerateDataKey*`/`kms:Decrypt` de la CMK solo vía SNS (topic cifrado).
- Escritura de logs bajo `/agent-host/*` solo si `enable_cloudwatch_logs`.

Deny explícitos (prevalecen sobre `AmazonSSMManagedInstanceCore`, que concede
`ssm:GetParameter` sobre `*`):

- `ssm:GetParameter*` y `kms:Decrypt` (por `kms:EncryptionContext:PARAMETER_ARN`)
  sobre `/agent-host/control` y `/agent-host/control/*` (secretos de la control app).
- `ssm:GetParametersByPath` sobre los paths padre `/agent-host` y `/agent-host/`.
- `ssm:GetParameter*` y `kms:Decrypt` (por `PARAMETER_ARN`) sobre
  `/agent-host/remote-start` y `/agent-host/remote-start/*`: el token solo lo usa
  la Lambda de start, con su propio rol.

El host sigue leyendo `/agent-host/config/*`, `/agent-host/common/*` y
`/agent-host/runtime/<runtime>/*`.

No hay `ec2:*`, `iam:*`, escritura S3, `ssm:PutParameter` ni `s3:DeleteObject`.

## Red de la instancia

`associate_public_ip_address` queda en `ignore_changes`: con la instancia
detenida el provider lo lee como `false` (AWS libera la IP) y, al ser ForceNew,
planificaría un reemplazo. Solo importa al lanzar. `aws_s3_object.host_bundle`
usa `create_before_destroy`; su clave cambia con el hash del bundle.

## Secretos

Terraform **no** gestiona los SecureString secretos: un refresh guardaría el
valor descifrado en el state aunque hubiera `ignore_changes` (#18). El humano
los crea y rota con `put_agent_secret` (docs/operations.md#secrets), cifrados
con `alias/agent-host`:

- `/agent-host/common/{gh_token,claude_code_oauth_token,anthropic_api_key,openai_api_key}`
- `/agent-host/runtime/<runtime>/<secret>` según el manifest
- `/agent-host/remote-start/token` si `enable_remote_start`

El output `secret_parameter_names` lista los nombres esperados. Los bloques
`removed { lifecycle { destroy = false } }` de `ssm.tf` hacen que Terraform
olvide los recursos antiguos sin borrar los parámetros. Un parámetro ausente
equivale a `REPLACE_ME`: el host lo omite y las Lambdas responden 401.

## Observabilidad

- SNS `${name}-alerts` cifrado con la CMK, con suscripción email opcional.
  Publican el host, la regla EventBridge (acotada por su ARN) y las alarmas
  `${name}-*` de la cuenta. La alarma compuesta y la red B además notifican al
  topic; `heartbeat-missing` y `cpu-presence` (componentes) no notifican.
- Red A: heartbeat `AgentHost/Heartbeat` faltante 15 min + presencia de CPU;
  la alarma compuesta invoca la Lambda `${name}-heartbeat-stop`
  (`lambda/stop.py`), cuyo rol solo permite `ec2:StopInstances` sobre esta
  instancia y logs; el permiso de invocación se limita al ARN de la alarma.
  La presencia de CPU exige muestras de 5 min durante la gracia de arranque
  (`ceil(boot_grace_minutes/5)+1`). Los log groups usan la CMK.
- Red B: CPU <3 % durante 60 min, deshabilitada por defecto
  (`enable_cpu_idle_safety = false`).
- EventBridge publica cambios de estado `running`/`stopped`/`terminated` en SNS.
- Log group `/agent-host/<name>` opcional con retención 14 días.
- Budget `${name}-monthly` filtrado por `Project=<name>`, avisos 80 % real y
  100 % previsto cuando hay `alert_email`.

## Costo

Sin NAT, EIP ni endpoints. La IP pública es efímera. Los costos relevantes son
EC2 on-demand, EBS gp3 (root + datos), snapshots, CloudWatch opcional, KMS/S3/SNS
y el budget (20 USD por defecto). `estimated_hourly_usd` es solo una referencia para el CLI.
