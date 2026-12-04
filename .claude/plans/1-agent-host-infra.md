# Plan — Issue #1: host de agentes en EC2 con Terraform

- **Rol:** planner
- **Issue:** #1 — https://github.com/gsulloa/agent-host-infra/issues/1
- **Rama:** `resolve-issue-1` (ya creada desde `main`; no cambiarla)
- **Base:** `main`
- **PR:** pendiente
- **Modelo:** `opencode/deepseek-v4.1-flash-free`
- **Etapa:** G1 (plan) · **Ronda:** 0
- **Estado del repo:** solo andamiaje del pipeline (`CLAUDE.md`, `AGENTS.md`,
  `Makefile`, `scripts/check.sh`, `.claude`, `.codex`, `.opencode`, `.tflint.hcl`,
  `.terraform-version`, `README.md`). No hay Terraform, `host/`, `bin/`, `tests/`,
  `docs/` ni `lambda/`. Este plan crea todo desde cero.

> Regla de ejecución: el coder implementa y commitea en `resolve-issue-1`; **no**
> ejecuta `terraform apply/destroy/state/import`, no usa AWS ni credenciales de
> producción, no hace push/PR/merge. El humano aplica la infraestructura y valida
> los criterios que requieren AWS real.

---

## 1. Decisiones de arquitectura que fija este plan

Estas decisiones resuelven las preguntas de la sección 13 con un default explícito.
El coder **no debe bloquearse** por ellas; implementa el default y deja el
comentario/parametrización correspondiente.

| # | Decisión | Default de este plan |
|---|---|---|
| 1 | Cuenta y región | Cuenta/perfil del operador vía `AWS_PROFILE`; región `us-east-1`. Nada de credenciales en repo. Nombres de buckets con `data.aws_caller_identity.account_id`. |
| 2 | Tamaño/arquitectura | `arch = "arm64"`, `instance_type = "m7g.large"`. `arch = "x86_64"` se mapea a AMI `amd64` y permite `m7i.large`. |
| 3 | Acceso | SSM Session Manager como único acceso base. Tailscale queda documentado y deshabilitado (`enable_tailscale = false`); no se implementa en esta issue. |
| 4 | Auth Claude/Codex | Se crean parámetros SecureString placeholder para `gh_token`, `claude_code_oauth_token`, `anthropic_api_key`, `openai_api_key`; el humano carga el valor real con `aws ssm put-parameter --overwrite`. Preferencia documentada: OAuth/login persistido antes que API key. |
| 5 | Token GitHub | PAT fine-grained con expiración ≤90 días y solo repos necesarios, cargado en `/agent-host/common/gh_token`. GitHub App queda futura. |
| 6 | Política de actividad | Un agente en `running` **sí** cuenta. Un cliente conectado sin interacción, un agente esperando permiso y terminales/dev servers **no** cuentan. |
| 7 | Uptime máximo | `max_uptime_hours = 12`; `0` lo desactiva. `pin on` lo evita; `hold` no lo evita. Sin apagado nocturno forzado. |
| 8 | Encendido remoto | Lambda Function URL + bearer token + Atajo iOS (opción C), `enable_remote_start = true`. `workflow_dispatch` queda documentado como alternativa, sin workflow en esta issue. |
| 9 | Versión de Paseo | `RUNTIME_DEFAULT_VERSION=0.15.4` para coincidir con la app del Mac descrita en la issue; `agent_host_runtime_version = null` usa esa versión. Documentar cómo subir a 0.19.x cuando se actualicen los clientes. Diferencias de protocolo **[a verificar]**. |
| 10 | Encendido programado | No se implementa EventBridge Scheduler; queda documentado como futuro. |
| 11 | Multi-runtime | Un runtime activo por host. Varios runtimes queda fuera y documentado. |
| 12 | Segundo runtime | No se implementa; `_template` + tests de contrato son la prueba del contrato. |
| 13 | Volumen de datos | `data_volume_gb = 100`; parametrizable. |
| 14 | Notificaciones | SNS a email (`alert_email`, opcional). Push/ntfy/Telegram queda futuro. |
| 15 | CI | **Desviación aceptada:** el repo declara que no usa GitHub Actions y que el gate es local. No se crean workflows. Se dejan roles OIDC en bootstrap para cuando se habilite CI, pero la verificación real es `make check-strict` local. |
| 16 | `sudo` del usuario `agent` | Sin sudo (mínimo privilegio). Docker no se instala por defecto; si se habilita, el grupo `docker` equivale a root y se documenta el riesgo. |
| 17 | Red de seguridad de CPU | La alarma de CPU baja (red B de la issue) se implementa **deshabilitada por defecto** (`enable_cpu_idle_safety = false`): puede apagar un agente que espera al LLM con CPU ~0 y romper el criterio “agente running 60 min no se apaga”. La red A (heartbeat faltante + presencia de CPU) queda activa. |

### Desviaciones conscientes respecto al texto de la issue

1. **Sin workflows de GitHub Actions** (fase 6). `README.md` y
   `.claude/pipeline/PIPELINE.md` dicen que no hay CI remota y que el gate es
   `make check` / `make check-strict`. Se implementan roles OIDC de bootstrap y se
   documenta la futura activación, pero no `.github/workflows/`. El criterio de CI
   se cumple en su equivalente local y se deja constancia en README y PR.
2. **Alarma de CPU baja desactivada por defecto** por el conflicto con el criterio
   de agente en ejecución. Se implementa el recurso y se documenta cómo activarla.
3. **Bootstrap concentra KMS y bucket de artifacts.** Es la raíz que debe existir
   antes del state remoto; `modules/host` los consume por nombre/ARN. Evita ciclos
   y permite recrear `envs/prod` sin perder artifacts ni claves.
4. **Sin Docker, Tailscale, NAT, EIP, VPC endpoints, Packer, spot ni segundo
   runtime** en esta issue.

---

## 2. Alcance y exclusiones

### Fases de la sección 11 que se implementan

| Fase | Estado | Nota |
|---|---|---|
| 0. Decisiones y cuenta | **Sí** | README, `.gitignore`, `.tflint.hcl`, `.pre-commit-config.yaml` opcional, `bootstrap/`, roles OIDC, cost allocation tag. Cuenta/región parametrizadas. |
| 1. Infra genérica | **Sí** | `modules/network`, `modules/host`, cloud-init, `core/provision`, agent CLIs, SNS/budget. |
| 2. Contrato de runtime + Paseo | **Sí** | `_template`, `docs/runtimes.md`, tests de contrato, adapter `paseo`, fixtures. Señales empíricas **[a verificar]** y parametrizadas. |
| 3. Auto-apagado genérico | **Sí** | `agent-host-idle-check`, timer, kill switches, aviso T-5, `max_uptime`, tests con adapter falso, alarmas A y B (B gated). |
| 4. CLI local | **Sí** | `bin/agent-host` completo + `Makefile`. |
| 5. Encendido remoto | **Sí** | `modules/remote_start`, `lambda/start.py`, Atajo documentado, alternativa `workflow_dispatch` documentada. |
| 6. CI | **No** | Excluida por convención del repo; se documenta y se dejan roles OIDC. |
| 7. Observabilidad | **Parcial** | Métricas `AgentHost`, alarmas, EventBridge→SNS, logs opcionales. Dashboard y CloudWatch agent quedan documentados como opcionales. |
| 8. Opcionales | **No** | Tailscale, Packer, spot, VPC endpoints y segundo runtime quedan documentados como futuros. |

### Exclusiones explícitas

- No `terraform apply/destroy/state/import`, no `aws` de mutación, no push/PR/merge.
- No secretos reales en repo, `tfvars`, plan, state ni tests. Solo placeholders.
- No ingress en security groups, ni puerto 22 al mundo, ni EIP, ni NAT.
- No migrar `~/.paseo` del Mac; el host es instalación nueva.
- No alta disponibilidad, multi-AZ, autoscaling, Kubernetes, ECS ni Docker como
  runtime de orquestación.
- No AMI con Packer, no spot, no VPC endpoints, no Tailscale, no multi-runtime.
- No workflows de GitHub Actions ni releases.

---

## 3. Inventario de archivos

Todos son nuevos salvo los marcados **modificar**. El coder puede dividir un
`main.tf` en archivos temáticos siempre que respete rutas públicas
(`/opt/agent-host/...`), nombres de unidades, variables y outputs.

### 3.1 Bootstrap

| Archivo | Contenido |
|---|---|
| `bootstrap/versions.tf` | `required_version = "~> 1.11"`; provider `aws ~> 6.0`. |
| `bootstrap/main.tf` | State bucket `<account>-agent-host-tfstate` (versionado, SSE-KMS, TLS-only, public access block); artifacts bucket `<account>-agent-host-artifacts` (versionado, SSE-KMS, lifecycle no-current 30d y abort multipart 7d); CMK `alias/agent-host` con rotación anual y `prevent_destroy`; OIDC provider de GitHub y roles `agent-host-gha-{plan,apply,start}` con trust por `pull_request`, `environment:prod` y `ref`. |
| `bootstrap/variables.tf` | `region`, `name`, `github_repo`, `enable_github_oidc`, `create_github_oidc_provider`, `tags`. |
| `bootstrap/outputs.tf` | `state_bucket`, `artifacts_bucket`, `kms_key_arn`, `gha_role_arns`, `backend_hcl`. |
| `bootstrap/terraform.tfvars.example` | Valores no secretos. |
| `bootstrap/README.md` | Orden `init`, `plan`, `apply` humano; si el OIDC provider ya existe, import; cómo generar `backend.hcl`; state local de bootstrap. |

### 3.2 Red

| Archivo | Contenido |
|---|---|
| `modules/network/versions.tf` | Providers y versión. |
| `modules/network/main.tf` | VPC `10.42.0.0/16`, subnet pública `10.42.1.0/24` en 1 AZ, IGW, route table, SG **sin ingress**, egress TCP 443/80, UDP 123 y extras del manifest (`RUNTIME_EXTRA_EGRESS`, formato `tcp:PORT`/`udp:PORT`). Sin NAT, EIP ni endpoints. `map_public_ip_on_launch = true`. |
| `modules/network/variables.tf` | `name`, `vpc_cidr`, `subnet_cidr`, `runtime_extra_egress`, `tags`. |
| `modules/network/outputs.tf` | `vpc_id`, `subnet_id`, `availability_zone`, `security_group_id`. |
| `modules/network/README.md` | Justificación de costo y ausencia de ingress. |

### 3.3 Host (infra)

| Archivo | Contenido |
|---|---|
| `modules/host/versions.tf` | Providers `aws`, `archive`. |
| `modules/host/compute.tf` | `data.aws_ssm_parameter` de AMI Ubuntu 24.04 (`arm64`/`amd64`), `aws_key_pair` opcional (`var.ssh_public_key` vacío = solo SSM), `aws_instance` con subnet/SG/IAM profile, IP pública, `instance_initiated_shutdown_behavior = "stop"`, `disable_api_termination = true`, `user_data` mínimo desde `host/cloud-init.yaml.tftpl`, `user_data_replace_on_change = false`, IMDSv2 `required`, hop limit 1, tags de instancia `enabled`, root gp3 cifrado con CMK, `lifecycle { prevent_destroy = true; ignore_changes = [ami, user_data, tags["IdleShutdown"]] }`. |
| `modules/host/storage.tf` | `aws_ebs_volume` datos gp3 100 GiB cifrado con CMK, `prevent_destroy`, tag `Snapshot=daily`; `aws_volume_attachment` en `/dev/sdf`; rol/política DLM mínimo y `aws_dlm_lifecycle_policy` diario retención 7 sobre `Snapshot=daily`. |
| `modules/host/iam.tf` | Rol e instance profile de mínimo privilegio (ver §7). Sin `ec2:*`, sin escritura S3, sin IAM. |
| `modules/host/ssm.tf` | Parámetros `/agent-host/config/*` (String): `runtime`, `runtime_version`, `bundle_key`, `idle_minutes`, `boot_grace_minutes`, `warn_minutes`, `max_uptime_hours`, `node_version`, `agent_clis`, `runtime_local_ports`, `alerts_topic_arn`, `artifact_bucket`, `artifact_region`. Secretos SecureString con CMK y placeholder `REPLACE_ME` + `lifecycle { ignore_changes = [value] }`: `/agent-host/common/{gh_token,claude_code_oauth_token,anthropic_api_key,openai_api_key}`, `/agent-host/runtime/<runtime>/<secret>` desde `RUNTIME_REQUIRED_SECRETS`, `/agent-host/remote-start/token` si aplica. `prevent_destroy` en secretos. |
| `modules/host/bundle.tf` | `data.archive_file` de `host/` a `${path.root}/.terraform/host-bundle.tar.gz` (`type = "tar.gz"`, excluye `runtimes/*/tests/*` y `runtimes/*/fixtures/*`), `aws_s3_object` en `host-bundle/<sha256>.tar.gz`, `aws_ssm_parameter.bundle_key` con la key activa. La key cambia sin tocar `user_data`. |
| `modules/host/observability.tf` | SNS `agent-host-alerts` + suscripción email opcional; alarma A heartbeat faltante (15×1 min, `treat_missing_data=breaching`) compuesta con presencia de CPU (`CPUUtilization > -1`, missing=notBreaching) y acción `arn:aws:automate:<region>:ec2:stop`; alarma B CPU <3 % 60 min **gated** por `enable_cpu_idle_safety`; regla EventBridge `EC2 Instance State-change Notification` → SNS para `running/stopped/terminated`; log group opcional con retención 14d; `aws_budgets_budget` `agent-host-monthly` filtrado por `Project=agent-host` con avisos 80 % real y 100 % previsto. |
| `modules/host/variables.tf` | Variables de §3.9 y `runtime_manifest` (map parseado desde `manifest.env`), `kms_key_arn`, `artifacts_bucket`, `subnet_id`, `availability_zone`, `security_group_id`. |
| `modules/host/outputs.tf` | `instance_id`, `instance_az`, `data_volume_id`, `security_group_id`, `runtime`, `runtime_local_ports`, `alerts_topic_arn`, `remote_start_token_param`, `estimated_hourly_usd`, `ssm_session_command`, `ssh_config_snippet`. |
| `modules/host/README.md` | Contrato del módulo, cifrado, IAM y costos. |

### 3.4 Remote start

| Archivo | Contenido |
|---|---|
| `modules/remote_start/versions.tf` | Providers `aws`, `archive`. |
| `modules/remote_start/main.tf` | Lambda `agent-host-start` Python 3.12 arm64, 128 MB, timeout 10 s, `reserved_concurrent_executions = 1`, log group con retención; rol con `ec2:StartInstances` y `ec2:DescribeInstances` sobre el ARN de la instancia, `ssm:GetParameter` sobre el token y `kms:Decrypt` vía SSM; Function URL `AuthType=NONE`; `aws_lambda_permission` para `lambda:InvokeFunctionUrl` con `function_url_auth_type="NONE"`; sin permiso de invocación directa amplio. |
| `modules/remote_start/variables.tf` | `name`, `region`, `instance_id`, `instance_arn`, `token_param_name`, `kms_key_arn`, `tags`. |
| `modules/remote_start/outputs.tf` | `function_url` (sensitive), `function_arn`. |
| `modules/remote_start/README.md` | Token, rotación, 401, límites. |

### 3.5 Entorno prod

| Archivo | Contenido |
|---|---|
| `envs/prod/versions.tf` | `~> 1.11`; `aws ~> 6.0`, `archive ~> 2.7`. |
| `envs/prod/backend.tf` | Backend S3 vacío (`backend "s3" {}`), configurado con `-backend-config=backend.hcl`; `use_lockfile = true`, sin DynamoDB. |
| `envs/prod/backend.hcl.example` | Bucket/key/region/encrypt/use_lockfile; `backend.hcl` real se gitignora. |
| `envs/prod/main.tf` | `data.aws_caller_identity`, `data.aws_kms_alias.agent_host`, `data.aws_s3_bucket.artifacts`, parseo del manifest, módulos `network`, `host`, `remote_start` (count). |
| `envs/prod/variables.tf` | Variables de §3.9, validaciones de runtime/arch/versión. |
| `envs/prod/outputs.tf` | `instance_id`, `region`, `runtime`, `data_volume_id`, `ssm_session_command`, `ssh_config_snippet`, `remote_start_url` (sensitive), `alerts_topic_arn`, `artifacts_bucket`, `estimated_hourly_usd`. |
| `envs/prod/terraform.tfvars` | Valores no secretos: `region = "us-east-1"`, `name = "agent-host"`, `arch = "arm64"`, `instance_type = "m7g.large"`, `agent_host_runtime = "paseo"`, `agent_host_runtime_version = null`, `enable_remote_start = true`, `enable_tailscale = false`, `enable_cloudwatch_logs = false`, `max_uptime_hours = 12`, `monthly_budget_usd = 40`. |
| `envs/prod/README.md` | Bootstrap → backend → secretos → plan/apply humano → outputs. |
| `envs/prod/.terraform.lock.hcl` | Generado y commiteado con `darwin_arm64` y `linux_amd64` si `terraform` está disponible; si no, se reporta como omitido. |
| `bootstrap/.terraform.lock.hcl` | Igual para bootstrap. |

### 3.6 Host runtime scripts

| Archivo | Contenido |
|---|---|
| `host/cloud-init.yaml.tftpl` | Cloud-config mínimo (<16 KB): instala `awscli` v1, `jq`, `curl`, `unzip`; descarga el bundle desde `bundle_key`; extrae; ejecuta `/opt/agent-host/core/bin/agent-host-provision`. Estable, sin lógica de runtime. |
| `host/versions.env` | Pins no secretos: `NODE_MAJOR=22`, `CLAUDE_CODE_VERSION`, `CODEX_VERSION`, `GH_VERSION`, `PASEO_DEFAULT_VERSION=0.15.4`. Valores exactos verificados por el coder; si no hay red, pin semver conocido con comentario `# verificar`. |
| `host/core/provision` | Orquestador idempotente: monta datos, crea `agent`, paquetes base, AWS CLI v2, Node ≥22.16, escribe `/etc/agent-host/{host.env,idle.conf,versions.env}`, instala/arranca secrets, instala agent CLIs, cambia runtime (uninstall anterior si difiere), instala unidades, hardening sshd, unattended-upgrades de seguridad, `systemctl enable --now`. |
| `host/core/bin/agent-host-mount-data` | Resuelve el disco de datos por label/UUID/tamaño, `mkfs.ext4 -L agent-host-data` solo si no hay filesystem, escribe `fstab` con `nofail`, monta en `/home/agent`, `chown agent:agent`. Idempotente y con error claro si hay ambigüedad. |
| `host/core/bin/agent-host-fetch-bundle` | Lee `/agent-host/config/bundle_key`, descarga `s3://<artifacts>/<key>`, verifica tar, extrae a staging, `rsync` a `/opt/agent-host` excluyendo el symlink `runtime`, conserva permisos. |
| `host/core/bin/agent-host-provision` | Entrypoint estable para SSM: fetch bundle + exec `provision`. Es lo que invoca `agent-host provision`. |
| `host/core/bin/agent-host-secrets` | Lee `/agent-host/common/*` y `/agent-host/runtime/<runtime>/*`, omite `REPLACE_ME`, escribe `/run/agent-host/secrets.env` y `runtime.env` en `0600` dueño `agent`; exporta nombres `UPPER_SNAKE`; ejecuta `gh auth setup-git` si hay token real. Nunca loguea valores. |
| `host/core/bin/agent-host-idle-check` | Watcher descrito en §5.3. Acepta overrides solo para tests (`AGENT_HOST_ETC`, `AGENT_HOST_STATE_DIR`, `AGENT_HOST_RUNTIME_DIR`, `AGENT_HOST_NOW`, `AGENT_HOST_BOOT_TIME`, `AGENT_HOST_DRY_RUN`, `AGENT_HOST_RUN_AS`, `AGENT_HOST_METRICS`, `AGENT_HOST_IMDS_TAG_DIR`, `AGENT_HOST_LOCK_FILE`). |
| `host/core/lib/common.sh` | `log` JSON, `imds` con token, `imds_tag`, `publish_metrics`, `notify_once`, `shell_sessions_active`, `load_high`, `read_kv`, `write_state`. Sin nombres de runtime. |
| `host/core/systemd/agent-host-secrets.service` | `Type=oneshot`, `Restart=on-failure`, `After=network-online.target`, `RuntimeDirectory=agent-host`, ejecuta el binario de secretos. |
| `host/core/systemd/agent-host-idle.service` | `Type=oneshot`, ejecuta `agent-host-idle-check` con `Nice=10`, `IOSchedulingClass=idle`. |
| `host/core/systemd/agent-host-idle.timer` | `OnBootSec=2min`, `OnUnitActiveSec=60s`, `AccuracySec=5s`, `WantedBy=timers.target`. |
| `host/core/sshd/99-agent-host.conf` | `PasswordAuthentication no`, `KbdInteractiveAuthentication no`, `PermitRootLogin no`, `PubkeyAuthentication yes`; sin abrir puertos. |
| `host/core/idle.conf.tmpl` | Renderiza `IDLE_LIMIT_MIN`, `BOOT_GRACE_MIN`, `WARN_MIN`, `MAX_UPTIME_HOURS`, `SNS_TOPIC_ARN`, `METRICS_ENABLED` desde SSM. |
| `host/core/README.md` | Orden de arranque, montaje, secretos, watcher y recuperación. |

### 3.7 Agent CLIs

| Archivo | Contenido |
|---|---|
| `host/agents/claude-code/install.sh` | Instala `@anthropic-ai/claude-code@$CLAUDE_CODE_VERSION` con npm; idempotente; no toca `~/.claude`; no imprime secretos. |
| `host/agents/codex/install.sh` | Instala `@openai/codex@$CODEX_VERSION` con npm; idempotente; no toca `~/.codex`. |
| `host/agents/gh/install.sh` | Instala GitHub CLI `$GH_VERSION` desde release oficial arm64/amd64; idempotente; no ejecuta login. |
| `host/agents/README.md` | Cómo agregar un CLI y actualizar pins. |

### 3.8 Runtime adapters

| Archivo | Contenido |
|---|---|
| `host/runtimes/_template/manifest.env` | Contrato completo con valores de ejemplo válidos: `RUNTIME_NAME`, `RUNTIME_DEFAULT_VERSION`, `RUNTIME_ARCHS="arm64 x86_64"`, `RUNTIME_NODE_MIN`, `RUNTIME_REQUIRED_SECRETS`, `RUNTIME_LOCAL_PORTS`, `RUNTIME_EXTRA_EGRESS`, `RUNTIME_STATE_DIRS`, `RUNTIME_SUPPORTS_RELAY`. |
| `host/runtimes/_template/{install.sh,uninstall.sh,upgrade.sh}` | Stubs idempotentes, root, sin borrar estado, ejecutables. |
| `host/runtimes/_template/runtime.service` | Plantilla systemd `User=agent`, `EnvironmentFile=-/run/agent-host/secrets.env`, `Restart=on-failure`. |
| `host/runtimes/_template/health.sh` | Stub que sale 0; ejecutable; sin efectos. |
| `host/runtimes/_template/activity.sh` | Stub que imprime JSON válido `{"runtime":"template","status":"unknown","active":false,"signals":{},"reasons":[]}` y sale 0. |
| `host/runtimes/_template/pre-stop.sh` | Stub idempotente, <60 s. |
| `host/runtimes/_template/connect.sh` | `--info` imprime texto sin secretos; modo interactivo explica que es plantilla. |
| `host/runtimes/_template/README.md` | Pasos para copiar y completar. |
| `host/runtimes/paseo/manifest.env` | `RUNTIME_NAME=paseo`, `RUNTIME_DEFAULT_VERSION=0.15.4`, `RUNTIME_ARCHS="arm64 x86_64"`, `RUNTIME_NODE_MIN=22.16.0`, `RUNTIME_REQUIRED_SECRETS="daemon_password"`, `RUNTIME_LOCAL_PORTS="6767"`, `RUNTIME_EXTRA_EGRESS=""`, `RUNTIME_STATE_DIRS="/home/agent/.paseo"`, `RUNTIME_SUPPORTS_RELAY=true`. |
| `host/runtimes/paseo/install.sh` | `npm install -g @getpaseo/cli@$RUNTIME_VERSION`; crea `~/.paseo`; configura listen `127.0.0.1:6767`, relay, `requireProtectedSecurity=true`, hostnames y worktrees root; set-password solo si `DAEMON_PASSWORD` existe y no es placeholder; no arranca servicio. |
| `host/runtimes/paseo/uninstall.sh` | Deshabilita servicio y limpia binarios; **no** borra `~/.paseo`. |
| `host/runtimes/paseo/upgrade.sh` | Reinstala versión nueva sin borrar estado; por defecto delega en `install.sh`. |
| `host/runtimes/paseo/runtime.service` | `User=agent`, `EnvironmentFile=-/run/agent-host/secrets.env`, `ExecStart=/usr/bin/env PASEO_LISTEN=127.0.0.1:6767 PASEO_RELAY_ENABLED=true paseo daemon run --home /home/agent/.paseo`, `Restart=on-failure`, `KillSignal=SIGTERM`, `TimeoutStopSec=60`, hardening moderado. |
| `host/runtimes/paseo/health.sh` | `curl -fsS --max-time 4 127.0.0.1:6767/api/health` y `paseo status --json` con `connectedDaemon == "reachable"`; <5 s; exit 0/1. |
| `host/runtimes/paseo/activity.sh` | P1: `paseo ls -g --background --json`, cuenta `status=="running"`. P2: `lib/client-requests.sh` sobre `~/.paseo/daemon.log`, últimos 120 s, excluye `client_heartbeat,ping,fetch_agents_request`. Emite JSON del contrato; `status=unknown` y `active=false` si falta CLI/log/parseo; exit 0 siempre. |
| `host/runtimes/paseo/lib/client-requests.sh` | Parser `jq`/`awk` de líneas `msg:"ws_runtime_metrics"`, suma `inboundSessionRequestTypesTop` excluyendo claves; parámetros `--since`, `--exclude`; sin escritura. |
| `host/runtimes/paseo/pre-stop.sh` | `paseo daemon stop` con timeout 60; tolera daemon ya detenido. |
| `host/runtimes/paseo/connect.sh` | `--info` imprime comando `paseo --host ssh://agent-host ...`, túnel SSM y aviso de que el link/QR es secreto; interactivo ejecuta `paseo daemon pair --relay` (QR). |
| `host/runtimes/paseo/fixtures/paseo-ls-running.json` | Fixture anonimizado. |
| `host/runtimes/paseo/fixtures/paseo-ls-idle.json` | Fixture anonimizado. |
| `host/runtimes/paseo/fixtures/daemon-log-metrics.log` | Ventanas `ws_runtime_metrics` con heartbeats y requests reales. |
| `host/runtimes/paseo/fixtures/daemon-log-empty.log` | Sin métricas. |
| `host/runtimes/paseo/tests/activity.bats` | Tests del adapter con fake `paseo` y logs temporales. |
| `host/runtimes/paseo/tests/health-connect.bats` | Health con fake curl/paseo y `connect --info` sin secretos. |
| `host/runtimes/paseo/README.md` | Señales, **[a verificar]**, limitaciones de `paseo schedule`, pairing y versión. |

### 3.9 Variables principales

Genéricas: `region`, `name` (`agent-host`), `arch` (`arm64`), `instance_type`
(`m7g.large`), `root_volume_gb` (30), `data_volume_gb` (100), `vpc_cidr`,
`subnet_cidr`, `idle_minutes` (30), `boot_grace_minutes` (15), `warn_minutes` (5),
`max_uptime_hours` (12), `node_version` (22.16.0), `agent_clis`
(`["claude-code","codex","gh"]`), `ssh_public_key` (""), `enable_remote_start`,
`enable_tailscale` (false), `enable_cloudwatch_logs` (false),
`enable_cpu_idle_safety` (false), `alert_email` (null), `monthly_budget_usd` (40),
`instance_hourly_usd` (0.082), `tags`.

Runtime: `agent_host_runtime` (`paseo`), `agent_host_runtime_version` (null).

Validaciones: `arch in ["arm64","x86_64"]`; runtime con
`fileexists("${path.root}/../../host/runtimes/<runtime>/manifest.env")` (si la
validación con `path.root` falla en la versión local, usar `check`/`precondition`
en `locals` y dejar el error explícito); `node_version >= 22.16`; puertos del
manifest válidos; `idle_minutes > warn_minutes`; presupuesto > 0.

### 3.10 Lambda, CLI, tests, docs y archivos raíz

| Archivo | Contenido |
|---|---|
| `lambda/start.py` | Handler descrito en §4.5. Token en tiempo constante, solo GET/POST, 401 sin mutar, 405 otros métodos, sin loguear headers. |
| `lambda/README.md` | Contrato HTTP, variables y rotación. |
| `bin/agent-host` | CLI descrito en §6. |
| `.agent-host.env.example` | Variables cacheadas desde `terraform output`; sin secretos. |
| `tests/core/idle-check.bats` | Casos de §8.2. |
| `tests/core/secrets.bats` | Materialización de env, skip de `REPLACE_ME`, permisos. |
| `tests/contract/runtime-contract.bats` | Contrato de §8.3 para `host/runtimes/*`. |
| `tests/contract/helpers.bash` | Sandbox temporal, fake PATH, timeouts, aserciones sin dependencias externas. |
| `tests/fixtures/runtime-fake/{manifest.env,activity.sh,pre-stop.sh,health.sh,connect.sh}` | Adapter falso para tests del core; no vive en `host/runtimes/`. |
| `tests/fixtures/paseo/{paseo,paseo-fail}` | CLI falso para tests del adapter. |
| `tests/static/repo-invariants.bats` | Invariantes de seguridad y separación de capas. |
| `tests/README.md` | Cómo correr tests y qué está cubierto. |
| `docs/runtimes.md` | Contrato 6.2, cómo agregar un runtime, requisitos de elegibilidad, `_template`. |
| `docs/operations.md` | Runbook: start/stop, idle, hold/pin, secretos, snapshots, recuperación, cambio de runtime. |
| `docs/remote-start.md` | Atajo iOS, token, rotación, alternativa `workflow_dispatch` (sin workflow en esta issue). |
| `README.md` **modificar** | Quickstart, costos, seguridad, enlaces, gate local, apply humano. |
| `Makefile` **modificar** | Targets de §6.2. |
| `.gitignore` **modificar** | Agregar `backend.hcl`, `override.tf`, `crash.log`, `*.tfplan` ya cubierto; mantener `.agent-host.env`. |
| `.tflint.hcl` **modificar** | Agregar plugin `aws` con versión fija, además del plugin `terraform`. |
| `scripts/check.sh` **modificar** | Incluir en shellcheck/shfmt scripts Bash sin extensión (`bin/agent-host`, `host/core/provision`, `host/core/bin/*`, unidades no); conservar AVISO/STRICT. |
| `.pre-commit-config.yaml` | Opcional, espejo del gate: terraform_fmt, shellcheck, shfmt, gitleaks; no reemplaza `make check`. |

---

## 4. Diseño técnico resumido

### 4.1 Orden de bootstrap y estado

1. Humano aplica `bootstrap/` con state local; crea state bucket, artifacts bucket
   y CMK. No hay backend remoto todavía.
2. Humano genera `envs/prod/backend.hcl` desde el output `backend_hcl`.
3. `envs/prod` usa `data` por nombre/alias (`<account>-agent-host-artifacts`,
   `alias/agent-host`); no hay `terraform_remote_state` entre roots.
4. `modules/host` sube el bundle y publica `/agent-host/config/bundle_key`; la
   instancia se crea con `user_data` estable.

### 4.2 Montaje del volumen de datos

- Adjuntar en `/dev/sdf`; en Nitro aparece como `nvme`.
- El script busca primero `blkid -L agent-host-data`; si no, elige el disco no
  montado cuyo tamaño ≈ `data_volume_gb` y no es el root; si hay ambigüedad, falla
  con mensaje accionable. Guarda UUID en `/etc/agent-host/data-volume.env`.
- `mkfs.ext4` solo si no hay filesystem; `fstab` con `nofail`; monta en
  `/home/agent`; `chown` posterior. Nunca formatea el root.

### 4.3 Cambio de runtime sin recrear la VM

- `provision` compara `/var/lib/agent-host/runtime-current` con
  `AGENT_HOST_RUNTIME`.
- Si difiere: ejecuta `runtimes/<anterior>/uninstall.sh`, actualiza el symlink
  `/opt/agent-host/runtime`, ejecuta `runtimes/<nuevo>/install.sh`, reinicia
  `agent-host-runtime` y deja el estado anterior intacto en el volumen.
- El core no contiene nombres de runtime; solo lee `AGENT_HOST_RUNTIME`.

### 4.4 Secretos

- Terraform crea placeholders SecureString con `ignore_changes = [value]`; el
  state solo contiene `REPLACE_ME`.
- `agent-host-secrets` lee por path, omite placeholders, escribe env en tmpfs
  `0600 agent:agent`; `gh auth setup-git` solo con token real.
- Convención de exportación: `foo_bar` → `FOO_BAR`.
- Rotación: `put-parameter --overwrite` + `agent-host provision` o restart de
  `agent-host-secrets` y `agent-host-runtime`.

### 4.5 Contrato HTTP de remote start

- `POST` inicia; `GET` consulta estado; cualquier otro método 405.
- `Authorization: Bearer <token>` comparado con `hmac.compare_digest`; header
  case-insensitive; token inválido/ausente 401 **antes** de tocar EC2.
- Respuesta JSON `{status, instance_id, state}`; sin secretos ni headers.
- `reserved_concurrent_executions = 1`; rol solo start/describe; sin stop.

---

## 5. Pasos de implementación ordenados y verificables

Cada paso termina con una comprobación local; no se avanza con `make check` roto
por causas propias. Si una herramienta falta, se reporta como omitida y se sigue.

### P0 — Línea base y contrato

1. Confirmar rama `resolve-issue-1` y base `main` (`git status`, `git log`).
2. Ejecutar `make check` antes de cambios y registrar herramientas ausentes.
3. Releer `CLAUDE.md`, `PIPELINE.md`, `MODELS.md`, issue #1.

**Verificación:** baseline anotado en el handoff/PR; no hay cambios aún.

### P1 — Higiene del repo y gate

1. Actualizar `.gitignore` (`backend.hcl`, `override.tf`, `crash.log`).
2. Actualizar `.tflint.hcl` con plugin `aws` fijado.
3. Modificar `scripts/check.sh` para incluir scripts con shebang sin extensión;
   conservar `AVISO` y `STRICT`.
4. Agregar `.pre-commit-config.yaml` opcional.
5. Extender `Makefile` con targets de §6.2 sin romper `check`, `check-strict`,
   `test`, `fmt`.

**Verificación:** `bash -n scripts/check.sh`; `make check` sigue funcionando;
`make check-strict` falla solo por herramientas ausentes, no por sintaxis.

### P2 — Bootstrap, backend y esqueleto Terraform

1. Crear `bootstrap/` completo (state, artifacts, KMS, OIDC).
2. Crear `envs/prod/{versions,backend,backend.hcl.example,variables,outputs}.tf`,
   `terraform.tfvars` y README.
3. Parseo del manifest en `envs/prod/main.tf` y paso a módulos.
4. Si `terraform` está disponible: `terraform fmt -recursive`, `init -backend=false`,
   `validate`; generar lock con `darwin_arm64`/`linux_amd64`.

**Verificación:** `terraform fmt -check -recursive`; `terraform validate` por root;
`grep` de secretos reales vacío.

### P3 — `modules/network`

1. VPC/subnet/IGW/route table/SG.
2. Egress base + parseo de `RUNTIME_EXTRA_EGRESS`; cero bloques `ingress`.
3. Outputs.

**Verificación:** `terraform validate`; test estático de §8.4; `grep -n ingress`.

### P4 — `modules/host`

1. `compute.tf` (AMI, instancia, IMDSv2, stop behavior, protección).
2. `storage.tf` (EBS datos, attach, DLM).
3. `iam.tf` (rol/profile mínimo).
4. `ssm.tf` (config + secretos placeholder).
5. `bundle.tf` (archive + S3 object + bundle_key).
6. `observability.tf` (SNS, alarmas, EventBridge, budget, log group opcional).
7. Variables/outputs/README.

**Verificación:** `terraform validate`; tests estáticos de IMDS/encrypted/stop;
`terraform plan` humano posterior (no ejecutado por agentes).

### P5 — Core del host

1. `cloud-init.yaml.tftpl` mínimo y estable; `wc -c` < 16 KB.
2. `host/core/provision` y helpers (`mount-data`, `fetch-bundle`, `provision`).
3. `agent-host-secrets` + unidad.
4. `agent-host-idle-check` + `common.sh` + unidades/timer/idle.conf.
5. `sshd` hardening y unattended-upgrades de seguridad.
6. `host/versions.env`.

**Verificación:** `shellcheck`/`shfmt` (o AVISO si faltan); tests de core con
adapter falso; `bash -n` de scripts.

### P6 — Agent CLIs

1. `claude-code`, `codex`, `gh` con versiones fijadas.
2. Instalación idempotente, sin login ni secretos.

**Verificación:** shellcheck; revisión de que no escriben en `modules/`, `bin/` ni
en el core con nombres de runtime.

### P7 — Contrato de runtime y adapter Paseo

1. `_template` completo y válido para los tests de contrato.
2. `docs/runtimes.md` con contrato 6.2 y requisitos de elegibilidad.
3. `paseo`: manifest, install/uninstall/upgrade, unidad, health, activity,
   client-requests, pre-stop, connect, fixtures, tests y README.
4. Marcar explícitamente **[a verificar]** de la sección 6.3.

**Verificación:** `bats tests/contract`; `bats host/runtimes/paseo/tests`;
shellcheck; `activity.sh` aislado devuelve `active:false`.

### P8 — Tests del core y estáticos

1. `tests/fixtures/runtime-fake/`.
2. `tests/core/idle-check.bats` y `secrets.bats`.
3. `tests/static/repo-invariants.bats`.
4. `tests/contract/helpers.bash`.

**Verificación:** `bats -r tests`; correr casos de active/idle/unknown/timeout/JSON
inválido/pin/hold/boot grace/max uptime.

### P9 — CLI local y encendido remoto

1. `bin/agent-host` con todos los subcomandos y `.agent-host.env.example`.
2. `Makefile` con `up/down/status/ssh/tunnel/connect/hold/pin/logs/provision/plan/
   apply/lint/test/runtime-check/fmt`.
3. `lambda/start.py`, `modules/remote_start`, `docs/remote-start.md`.

**Verificación:** `bash -n bin/agent-host`; shellcheck; `--help` de todos los
subcomandos; `python3 -m py_compile lambda/start.py`; test estático de 401/hmac.

### P10 — Documentación y cierre

1. `README.md`, `docs/operations.md`, `docs/runtimes.md`, `docs/remote-start.md`.
2. Confirmar que no hay secretos, state, `.terraform/`, `backend.hcl` ni
   `.agent-host.env` trackeados.
3. `make check`; si hay herramientas, `make check-strict`.
4. Reportar herramientas omitidas y criterios que requieren AWS real.

**Verificación:** `git status --short` solo con archivos previstos; `make check`;
`grep -ri paseo modules/ bin/ host/core/ host/agents/` sin resultados.

---

## 6. CLI local y Makefile

### 6.1 `bin/agent-host`

Bash estricto (`set -euo pipefail`), sin lógica de runtime. Configuración:

- `refresh-config`: `terraform -chdir=envs/prod output -json`, escribe
  `.agent-host.env` (gitignored) con `INSTANCE_ID`, `AWS_REGION`, `RUNTIME`,
  `LOCAL_PORTS`, `HOURLY_PRICE`, `REMOTE_START_URL` (no token).
- Carga `.agent-host.env`; variables de entorno tienen prioridad.
- Requiere `aws`, `jq`; `terraform` solo para refresh.
- Reintentos con backoff y timeouts explícitos; mensajes accionables.

Subcomandos:

| Comando | Acción |
|---|---|
| `start` / `up` | `ec2 start-instances` (idempotente si ya corre), `wait instance-running`, esperar SSM `Online` (máx. 180 s), ejecutar `runtime/health.sh` por SSM con 60 reintentos de 5 s, ejecutar `connect.sh --info`, imprimir duración. |
| `stop` / `down [--force]` | Salvo `--force`, `runtime/pre-stop.sh` por SSM; `ec2 stop-instances`; `wait instance-stopped`. |
| `status` | Estado EC2, runtime, health, `state.json` del watcher, uptime y costo estimado con `HOURLY_PRICE`. |
| `ssh` | `aws ssm start-session --target <id>`; imprime además el snippet de `~/.ssh/config` con ProxyCommand SSM. |
| `tunnel [port]` | `AWS-StartPortForwardingSession` al primer puerto de `RUNTIME_LOCAL_PORTS` (default 6767). |
| `connect` | `AWS-StartInteractiveCommand` con `sudo -u agent /opt/agent-host/runtime/connect.sh`; `--info` para no interactivo. |
| `hold <dur>` | Parsea `30m`, `1h`, `2h30m`; escribe epoch en `/var/lib/agent-host-idle/hold-until` por SSM. |
| `pin on\|off` | `ec2 create-tags`/`delete-tags` con `IdleShutdown=disabled`/`enabled`; documenta que requiere permiso local. |
| `logs [runtime\|idle\|provision]` | `journalctl -u ...` por SSM, con `--follow` opcional. |
| `provision` | Ejecuta `/opt/agent-host/bin/agent-host-provision` por SSM y muestra salida. |

### 6.2 `Makefile`

Agregar sin quitar los actuales:

```
up down status ssh tunnel connect hold pin logs provision plan apply lint test runtime-check fmt check check-strict
```

- `up`/`down`/etc. delegan en `./bin/agent-host`.
- `plan`: `terraform -chdir=envs/prod init -backend-config=backend.hcl` + `plan`.
- `apply`: solo humano; el Makefile imprime advertencia y el agente no lo ejecuta.
- `lint`/`test`: `scripts/check.sh`; `runtime-check`: `bats tests/contract`.
- `fmt`: conserva `scripts/check.sh --fmt`.

---

## 7. Seguridad: IAM, SG, IMDSv2, cifrado, secretos y blast radius

### 7.1 Instance profile (mínimo privilegio)

Permitido:

- `AmazonSSMManagedInstanceCore` (SSM Session Manager / Run Command).
- `ssm:GetParameter`, `ssm:GetParameters`, `ssm:GetParametersByPath` sobre
  `arn:aws:ssm:<region>:<account>:parameter/agent-host/*`.
- `kms:Decrypt` sobre la CMK `alias/agent-host` con condición
  `kms:ViaService = ["ssm.<region>.amazonaws.com", "s3.<region>.amazonaws.com"]`.
- `s3:GetObject` sobre `<artifacts>/host-bundle/*`.
- `cloudwatch:PutMetricData` con condición
  `cloudwatch:namespace = "AgentHost"`.
- `logs:CreateLogStream`/`PutLogEvents` sobre `/agent-host/*` (solo si logs
  habilitados).
- `sns:Publish` sobre el topic `agent-host-alerts`.

Prohibido explícitamente: `ec2:*`, `iam:*`, `sts:AssumeRole` amplio, escritura en
S3, `ssm:PutParameter`, `s3:DeleteObject`, `kms:*` fuera de decrypt. El apagado se
hace desde el SO con `systemctl poweroff` + `instance_initiated_shutdown_behavior`.

### 7.2 Security group

- **Cero ingress**, ni 22, ni 6767, ni ICMP.
- Egress: TCP 443 y 80, UDP 123 (NTP), más `RUNTIME_EXTRA_EGRESS` del manifest
  (por defecto vacío; Tailscale no se instala).
- Sin EIP, sin NAT, sin VPC endpoints. La IP pública es efímera y solo existe
  encendida.
- Los clientes entran por SSM (IAM/CloudTrail) o por relay saliente del runtime.

### 7.3 IMDSv2

- `http_tokens = "required"`, `http_put_response_hop_limit = 1`,
  `http_endpoint = "enabled"`, `instance_metadata_tags = "enabled"`.
- El hop limit 1 reduce SSRF desde contenedores; sin Docker por defecto.
- Los agentes pueden leer IMDS y las credenciales del instance profile: se acepta
  el riesgo y se minimiza el rol. No hay permisos de terminación ni de escritura.

### 7.4 Cifrado y borrado

- CMK `alias/agent-host` con rotación anual; root y datos cifrados con ella.
- Snapshots DLM cifrados con la misma CMK.
- `prevent_destroy` en instancia, volumen de datos, CMK, buckets y secretos.
- `disable_api_termination = true` en la instancia; el humano lo desactiva para
  destruir.
- State bucket y artifacts: versionado, public access block, TLS-only, SSE-KMS.
- `delete_on_termination = true` solo en root; el volumen de datos se conserva.

### 7.5 Secretos

- Ningún valor real en repo, `tfvars`, plan, state, tests ni logs.
- Parámetros SecureString con placeholder e `ignore_changes = [value]`.
- Materialización en `/run` (tmpfs) `0600 agent:agent`; no en disco persistente.
- `agent-host-secrets` omite `REPLACE_ME`; no loguea valores.
- Rotación documentada; PAT de GitHub ≤90 días.
- El link/QR de pairing de Paseo se trata como secreto; no se imprime en logs.

### 7.6 Blast radius resumido

| Componente | Peor caso | Mitigación |
|---|---|---|
| Agente/prompt injection en la VM | Lee tokens presentes y usa el instance profile | Sin `ec2:*`, sin IAM, sin escritura S3, S3 solo bundle, SSM solo prefijo, tokens de alcance mínimo y expiración corta |
| Token de remote start robado | Enciende la VM | Solo start/describe, concurrencia 1, auto-apagado; no stop/terminate |
| SG | Escaneo externo | Sin ingress; `nmap` no ve puertos |
| Pérdida de instancia | Pierde root, no datos | Volumen de datos separado, `prevent_destroy`, snapshots |
| State/artifacts | Fuga de configuración | Buckets privados, cifrados, versionados, TLS-only; state solo placeholders |
| CI OIDC | Rol de apply amplio | Roles separados, trust por repo/entorno, sin access keys; CI no se activa en esta issue |

---

## 8. Pruebas

### 8.1 Qué valida `make check`

El `scripts/check.sh` actual ya:

1. Descubre directorios con `*.tf` y archivos `*.sh`/`*.bash` (excluye `.git`,
   `.terraform`, `node_modules`).
2. Si hay Terraform: `terraform fmt -check -recursive`, `terraform init
   -backend=false`, `terraform validate` por directorio.
3. `tflint --init` + `tflint --recursive` si existe `.tflint.hcl`.
4. `trivy config --exit-code 1 .` y `checkov -d . --framework terraform`.
5. `shellcheck` y `shfmt -d` sobre los scripts.
6. `bats -r tests` si existe `tests/`.
7. `python3 scripts/check-codex.py` si existen `python3` y `codex`.
8. `gitleaks detect --no-git --redact`.
9. Cada herramienta ausente imprime `AVISO: falta X; comprobación omitida`; con
   `STRICT=1` (`make check-strict`) el gate termina en error.

El coder **modifica** `check.sh` para incluir scripts Bash sin extensión
(`bin/agent-host`, `host/core/provision`, `host/core/bin/*`), porque hoy el
`find` solo toma `*.sh`/`*.bash` y dejaría fuera el CLI y el watcher.

### 8.2 Tests del core (`tests/core/*.bats`)

Sin dependencias externas (nada de `bats-support`/`bats-assert`). Cada test crea
un `tmpdir`, un runtime falso y usa overrides:

| Caso | Resultado esperado |
|---|---|
| Adapter `active:true` | `decision=keep`, `last-activity=now`, `RuntimeActive=1`. |
| Adapter `active:false`, idle >30 min | `decision=shutdown`, `pre-stop.sh` ejecutado, `poweroff` simulado (`AGENT_HOST_DRY_RUN=1`). |
| Adapter `unknown` | No mantiene viva la VM; a los 30 min apaga; queda en log/métrica. |
| Adapter con JSON inválido | Igual que `unknown`; no rompe el script. |
| Adapter que tarda >15 s | `timeout`, tratado como inactivo. |
| 3 fallos seguidos | `systemctl restart agent-host-runtime` una sola vez; contador reseteado. |
| Boot grace 15 min | No apaga antes de 15 min aunque no haya actividad. |
| `pin on` (`IdleShutdown=disabled`) | `keep` siempre; no apaga por idle. |
| `hold` futuro | `keep`; hold expirado vuelve a idle normal. |
| `max_uptime_hours` | Apaga al superar 12 h salvo `pin`; `hold` no lo evita. |
| Aviso T-5 | `notify_once` una vez por episodio, no en cada tick. |
| `state.json` | JSON con `runtime`, `idle_seconds`, `core_signals`, `runtime_signals`, `hold_until`, `pinned`, `decision`. |
| Solapamiento | `flock` evita dos ejecuciones simultáneas. |
| Secrets | Escribe env `0600 agent`, omite `REPLACE_ME`, no imprime valores; `gh auth setup-git` solo con token real. |

Los tests no requieren root: `AGENT_HOST_RUN_AS=""`, `AGENT_HOST_DRY_RUN=1`,
`AGENT_HOST_METRICS=off`, `AGENT_HOST_IMDS_TAG_DIR` y `AGENT_HOST_LOCK_FILE`.

### 8.3 Tests de contrato (`tests/contract/*.bats`)

Recorren **todos** los directorios de `host/runtimes/*` (`_template` y `paseo`):

1. `manifest.env` existe y define todas las claves del contrato; `RUNTIME_NAME`
   coincide con el directorio (salvo `_template`, que declara `template`);
   `RUNTIME_ARCHS` incluye `arm64`.
2. Scripts obligatorios existen, son ejecutables y tienen shebang:
   `install.sh`, `uninstall.sh`, `upgrade.sh`, `health.sh`, `activity.sh`,
   `pre-stop.sh`, `connect.sh`, `runtime.service`.
3. `activity.sh` con sandbox/fake CLI: exit 0, JSON válido, campos `runtime`,
   `status`, `active`, `signals`, `reasons`; `status ∈ {ok,unknown}`; `active`
   booleano; tiempo <10 s.
4. `activity.sh` con CLI que falla: `status=unknown`, `active=false`, exit 0.
5. `connect.sh --info`: exit 0 y no imprime `token`, `password`, `Bearer` ni
   secretos.
6. `health.sh`: exit 0 con dependencias sanas y distinto de 0 con fallo; <5 s.
7. `shellcheck` limpio si está instalado; si no, AVISO y skip.
8. `install.sh`/`uninstall.sh` no se ejecutan (requieren root/red); se valida
   estáticamente que `uninstall.sh` no borra `RUNTIME_STATE_DIRS`.

`tests/fixtures/runtime-fake/` implementa las variantes active/idle/unknown/
timeout/JSON inválido para el core y **no** se descubre como runtime real.

### 8.4 Tests estáticos (`tests/static/repo-invariants.bats`)

- `grep -ri paseo modules/ bin/ host/core/ host/agents/` sin resultados.
- `modules/network` no contiene bloques `ingress`.
- `modules/host` contiene `http_tokens = "required"`,
  `instance_initiated_shutdown_behavior = "stop"`, `encrypted = true`,
  `disable_api_termination = true`, `prevent_destroy = true`.
- `cloud-init.yaml.tftpl` < 16 KB.
- No hay `access_key`, `secret_key`, `AWS_ACCESS_KEY_ID` ni tokens reales.
- `.gitignore` cubre `backend.hcl`, `.agent-host.env`, `*.tfstate*`, `*.tfplan`.

### 8.5 Herramientas ausentes hoy

El entorno actual no garantiza `terraform`, `tflint`, `trivy`, `checkov`,
`shellcheck`, `shfmt`, `bats` ni `gitleaks`. El gate ya las reporta como
`AVISO: ... comprobación omitida`; `make check-strict` falla si falta alguna.
El coder debe:

1. Correr `make check` y guardar la lista de omitidas.
2. Correr `make check-strict` solo si las herramientas están; si no, reportar que
   no puede ejecutarse y por qué.
3. No simular resultados ni desactivar comprobaciones para “pasar”.
4. Declarar en el handoff/PR: herramienta, motivo y archivos que quedaron sin
   verificar.

### 8.6 Verificaciones que requieren AWS (humano)

No las ejecuta el coder; quedan en la PR como pendientes de verificación humana:

`terraform apply`, `plan` 0 cambios, `nmap`, `make up` <4 min, apagado <35 min,
red A <75 min, pin/hold, notificaciones SNS, taint conservando datos, pairing y
persistencia de Paseo.

---

## 9. Criterios de aceptación (sección 12) → archivos/pruebas

| Criterio §12 | Implementación | Verificación |
|---|---|---|
| `terraform plan` sobre aplicado da 0 cambios | `ignore_changes` en AMI, `user_data`, `tags["IdleShutdown"]`, valores SSM; recursos declarativos; sin timestamps aleatorios | Humano: `terraform plan`; coder: `validate`/revisión |
| fmt, validate, tflint, trivy, checkov en CI vía OIDC sin access keys | `bootstrap` roles OIDC; `make check-strict` local | **Desviación:** gate local; roles sin workflows; documentado |
| State sin secretos reales | SecureString placeholder + `ignore_changes` | `terraform show -json` humano + `gitleaks` + revisión de `*.tf` |
| SG sin ingress; nmap sin puertos | `modules/network` sin `ingress` | Test estático + `nmap` humano |
| IMDSv2 required, shutdown stop, volúmenes encrypted | `modules/host/compute.tf`, `storage.tf` | Test estático + `terraform plan` humano |
| `grep -ri paseo modules/ bin/ host/core/ host/agents/` vacío | Separación core/adapter | Test estático §8.4 |
| `make up` desde stopped, health OK <4 min | `bin/agent-host` espera SSM y health con reintentos | Humano cronometra |
| Encendido teléfono 1 acción; token inválido 401 sin mutar | `modules/remote_start` + `lambda/start.py` | Humano con Atajo; revisión estática de hmac/orden |
| Encendida sin uso → stopped <35 min | `idle-check` + timer 60 s + pre-stop ≤60 s | Tests core; humano |
| Tras última actividad → stopped <35 min | Señales core/runtime actualizan `last-activity` | Tests core; humano |
| `pin on`/`hold 2h` no apaga; al expirar apaga <35 min | IMDS tag + `hold-until` | Tests core; humano |
| Watcher detenido → red A stopped <75 min | Alarma heartbeat 15 min + presencia CPU + `ec2:stop` | Humano deshabilita el timer |
| Adapter `unknown`/falla/timeout → apaga <35 min | `timeout 15`, JSON inválido, restart único | Tests core; humano |
| Llegan aviso T-5 y notificación `stopped` | `notify_once` + SNS + EventBridge | Test core; humano |
| Recrear instancia (taint) conserva datos | EBS separado, attach, `prevent_destroy` | Humano `taint`/apply controlado |
| Contrato pasa para todos los runtimes | Tests §8.3 | `bats tests/contract` |
| Paseo: agente `running` 60 min no apaga | `activity.sh` P1 `running_agents` | Test adapter con fake + humano |
| Paseo: persisten worktrees, historial, logins y pairing | Estado en `/home/agent`; `uninstall` no borra | Humano stop/start y pairing |
| `agent-host connect` pairing desde cero <2 min | `connect.sh` + `bin/agent-host connect` | Humano |
| `activity.sh` solo devuelve `active:false` | Excluye `fetch_agents_request`; no cuenta heartbeats | Test adapter/contrato |

Criterios marcados “humano” no pueden cerrarse sin `apply` y credenciales; el coder
entrega código, tests y una nota explícita de pendientes.

---

## 10. Costos y apagado (sección 9) en el código

### 10.1 Decisiones que contienen el costo

- Sin NAT Gateway, sin EIP, sin VPC endpoints, sin ALB, sin RDS.
- On-demand; `use_spot` no se implementa.
- `m7g.large` por defecto; `m7g.xlarge`/`t4g.*` solo por variable.
- IP pública solo mientras corre.
- EBS root 30 GiB + datos 100 GiB gp3; snapshots DLM retención 7.
- S3 artifacts: lifecycle no-current 30d, abort multipart 7d.
- Lambda 128 MB, timeout 10 s, concurrencia reservada 1.
- CloudWatch logs **opt-in** (`enable_cloudwatch_logs=false`) con retención 14d.
- Alarmas mínimas (heartbeat, presencia CPU, CPU baja gated).
- Budget `agent-host-monthly` = 40 USD con avisos al 80 % real/100 % previsto.

Estimación de referencia (us-east-1, a verificar con pricing vigente):

| Concepto | USD/mes aprox. |
|---|---|
| EC2 `m7g.large` 88 h | ~7,2 |
| IPv4 pública 88 h | ~0,4 |
| EBS 130 GiB gp3 | ~10,4 |
| Snapshots | ~1-2 |
| CloudWatch | ~2-3 |
| KMS/S3/Lambda/SNS/SSM | ~1-1,5 |
| **Total típico** | **~22-25** |
| Apagada todo el mes | **~13-15** |

### 10.2 Apagado

- Timer cada 60 s; `IDLE_LIMIT_MIN=30`, `BOOT_GRACE_MIN=15`, `WARN_MIN=5`.
- `last_activity` arranca en `boot_time`: una VM encendida y no usada apaga a ~30 min.
- Aviso a T-5 por SNS + `wall` con `agent-host hold 1h`.
- `pre-stop.sh` ≤60 s, `systemctl stop agent-host-runtime`, `sync`,
  `systemctl poweroff` (stop por `instance_initiated_shutdown_behavior`).
- Peor caso: 30 + 1 tick + ~2 pre-stop/apagado < 35 min.
- `max_uptime_hours=12` apaga aunque haya actividad, salvo `pin`.
- `hold` y `pin` inhiben solo el idle; el hold se borra al arrancar.
- Red A: heartbeat faltante 15 min + presencia de CPU → `ec2:stop` (<75 min).
- Red B (CPU <3 % 60 min) implementada pero deshabilitada por defecto.

---

## 11. Riesgos y decisiones abiertas (sección 13)

| # | Pregunta/riesgo | Default y mitigación |
|---|---|---|
| 1 | Cuenta/región | Perfil del operador; `us-east-1`; nombres por account id; `sa-east-1` documentado como ~50-60 % más caro. |
| 2 | Tamaño/x86 | `m7g.large` arm64; `arch=x86_64`/`m7i.large` disponible; verificar toolchains arm64 antes de aplicar. |
| 3 | SSM vs Tailscale | SSM; Tailscale documentado, `enable_tailscale=false`, sin código. |
| 4 | Auth Claude/Codex | Placeholders; OAuth/login persistido preferido; API key soportada; no se valida login sin AWS. |
| 5 | Token GitHub | PAT fine-grained 90 días, repos mínimos; GitHub App futura. |
| 6 | Actividad de cliente/permiso/dev server | No cuentan; solo `running` y requests de cliente reales; documentado y testeado con fake. |
| 7 | Tope 12 h / apagado nocturno | 12 h; sin apagado nocturno; `pin` lo evita; hold no. |
| 8 | Remote start | Function URL + Atajo iOS; alternativa `workflow_dispatch` documentada, no implementada. |
| 9 | Versión Paseo | 0.15.4 para coincidir con el Mac; subir a 0.19.x es cambio de variable + verificación de protocolo. **[a verificar]** |
| 10 | Encendido programado | No; EventBridge Scheduler documentado como futuro. |
| 11 | Multi-runtime | Uno activo; multi-runtime requeriría `agent-host-runtime@.service` y OR de señales, fuera de alcance. |
| 12 | Segundo runtime | `_template` + contrato; candidatos T3 Code/Orca no investigados. |
| 13 | Tamaño datos | 100 GiB; variable. |
| 14 | Notificaciones | SNS email; push futuro. |
| 15 | Formato interno del log de Paseo | Frágil; parser aislado en `client-requests.sh`, fixtures, `unknown` si falla, nunca mantiene viva la VM. |
| 16 | `paseo daemon run`/SIGTERM/relay | **[a verificar]** contra 0.15.4; unidad con `KillSignal=SIGTERM` y timeout 60; pre-stop tolerante. |
| 17 | Permisos de Function URL | **[a verificar]** `lambda:InvokeFunctionUrl` con `NONE`; el plan incluye el permiso mínimo y el reviewer debe validar. |
| 18 | `path.root` en validaciones | **[a verificar]** en TF 1.11; fallback a `check`/`precondition`. |
| 19 | OIDC provider ya existente | `create_github_oidc_provider` + instrucción de `terraform import`; no borrar el existente. |
| 20 | `terraform`/bats ausentes | Reportar omitidas; no relajar `check-strict`; CI local equivalente. |
| 21 | Costos reales | Verificar pricing; budget y alarmas; sin recursos siempre encendidos. |
| 22 | Blast radius de agentes | Tokens de alcance mínimo, sin permisos AWS peligrosos, sin Docker/sudo por defecto; riesgo aceptado y documentado. |

---

## 12. Checklist de cierre del coder (G2)

- [ ] Solo archivos del inventario; nada de `.terraform/`, state, `backend.hcl`,
      `.agent-host.env`, secretos ni logs.
- [ ] `make check` ejecutado; omitidas reportadas con motivo.
- [ ] `make check-strict` ejecutado si las herramientas existen; si no, explicado.
- [ ] `terraform fmt -check -recursive` y `terraform validate` si hay terraform.
- [ ] `bats -r tests` si hay bats.
- [ ] `grep -ri paseo modules/ bin/ host/core/ host/agents/` vacío.
- [ ] `wc -c host/cloud-init.yaml.tftpl` < 16384.
- [ ] Commits en `resolve-issue-1`, sin push/PR/merge.
- [ ] Nota de pendientes humanos (apply, nmap, tiempos, SNS, pairing, taint).
- [ ] Modelo efectivo y fallback registrados para el reviewer.

**Resultado esperado:** `PLAN: READY` — `.claude/plans/1-agent-host-infra.md`.

