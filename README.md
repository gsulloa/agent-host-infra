# agent-host-infra

VM on-demand en AWS para orquestadores de agentes (Paseo, T3 Code, etc.), con
apagado automático por inactividad, estado persistente, acceso solo por SSM y
un CLI local. Terraform fija `1.11.4`; no hay GitHub Actions. El despliegue se
ejecuta expresamente, por un humano o por un colaborador autorizado tras revisar
el plan; las etapas planner/coder/reviewer solo preparan y verifican cambios.

## Arquitectura

```
bootstrap/            bucket de state, artifacts, CMK y roles OIDC
envs/prod/            VPC + host + remote start (state remoto)
modules/network/      VPC 10.42.0.0/16, sin ingress, sin NAT ni endpoints
modules/host/         Ubuntu 24.04 arm64, SSM, EBS de datos, DLM, alarmas
modules/remote_start/ Lambda + Function URL para despertar el host
host/core/            provisioner, secrets, mount, fetcher, idle watcher
host/agents/          instaladores de Git, claude-code, codex y gh
host/runtimes/        adaptadores por runtime (contrato + Paseo)
bin/agent-host        CLI de operación
lambda/start.py       handler de la Function URL
```

El runtime activo se elige en `envs/prod/terraform.tfvars`
(`agent_host_runtime`); el host no conoce nombres de runtime. El contrato para
añadir uno está en [docs/runtimes.md](docs/runtimes.md).

## Requisitos

- Terraform 1.11.x, AWS CLI v2 con el plugin de Session Manager y `jq`.
- Credenciales AWS con permiso para `apply` en la cuenta objetivo.
- `bats`, `shellcheck`, `tflint`, `trivy`, `checkov`, `shfmt`, `gitleaks`, `node`
  (test DOM de la PWA), `python3` (tests y validación de Codex) y el CLI `codex`
  (valida `.codex/`) para el gate completo; `make check` avisa cuáles faltan y
  `make check-strict` falla si falta alguno. `zsh` es opcional: si está
  instalado, los tests ejecutan también ahí los helpers de secretos documentados.

## Puesta en marcha

1. **Bootstrap una vez** (state local, luego remoto). Revisa `terraform.tfvars`
   (sin secretos) y aplica solo un plan revisado durante un despliegue autorizado:

   ```sh
   cd bootstrap
   cp terraform.tfvars.example terraform.tfvars
   terraform init && terraform plan
   terraform apply
   terraform output -raw backend_hcl > ../envs/prod/backend.hcl
   ```

2. **Entorno de producción**. Aplica solo un plan revisado durante un despliegue
   autorizado:

   ```sh
   cd envs/prod
   terraform init -backend-config=backend.hcl
   terraform plan
   terraform apply
   ```

3. **Secretos** (fuera del repo y fuera del state; Terraform no los crea ni gestiona):

   Define una vez en tu shell el helper `put_agent_secret` de
   [docs/operations.md](docs/operations.md#secrets) (archivo temporal privado;
   el valor no pasa por argv, el historial ni la terminal) y ejecuta:

   ```sh
   put_agent_secret /agent-host/common/gh_token
   ```

   Completa también la contraseña del runtime, la autenticación de los agentes
   elegidos y el token de remote start si se habilita. Después de crearlos (la lista sale de
   `terraform output -json secret_parameter_names`), refresca el CLI y vuelve a provisionar como indica el paso 4.
   Rutas en
   [envs/prod/README.md](envs/prod/README.md).

4. **CLI local**:

   ```sh
   ./bin/agent-host refresh-config
   ./bin/agent-host provision
   ./bin/agent-host up
   ./bin/agent-host status
   ./bin/agent-host ssh
   ./bin/agent-host down
   ```

   `refresh-config` cachea outputs en `.agent-host.env`; `provision` se ejecuta
   con la instancia inicial aún online en SSM; `up` inicia, espera SSM y health.

   Atajos: `make up`, `make down`, `make status`, `make ssh`, `make tunnel`,
   `make logs`, `make hold`, `make pin`, `make provision`, `make connect`, `make setup`.

   El CLI usa entorno explícito > archivo > defaults. `AGENT_HOST_CONFIG`
   permite elegir otro archivo; este se lee como pares literales, sin ejecutar
   comandos. Una variable explícitamente vacía no toma el valor del archivo:
   los campos con default usan ese default y `INSTANCE_ID` requiere valor.

5. **Encendido remoto** (opcional): Function URL + token; ver
   [docs/remote-start.md](docs/remote-start.md).

Para preparar su entorno personal después de desplegar el bundle actualizado
(sustituya `<perfil>` por su perfil de AWS CLI):

```sh
AWS_PROFILE=<perfil> make setup
```

El asistente enciende y espera el host, verifica que la sesión no tenga logging
SSM habilitado y guía Git, nvm/Node de proyectos y los logins GitHub, Codex con
ChatGPT y Claude con suscripción como `agent`. Las aprobaciones ocurren en su
navegador local; puede omitir pasos y reanudar con el mismo comando sin borrar
sesiones/repos. Los datos quedan en `/home/agent` cifrado y una lease propia
acota el hold de setup a 60 minutos, conservando pin y max uptime. No despliega
un bundle faltante ni cambia credenciales del servicio. Lea el
[primer uso y reanudación](docs/operations.md#interactive-personal-setup),
incluidos los requisitos de logging, cachés persistentes y costos.

Antes de darlo por operativo, completa el [ensayo humano del primer uso](docs/operations.md#first-use-acceptance-human).
El gate local no valida AWS, pairing, formatos reales de actividad ni apagado.

## Operación

- Apagado por inactividad: 30 min con el runtime inactivo; tope de 12 h.
  `make hold ARGS=2h` o `make pin ARGS=on` para excepciones.
- App web para el teléfono (encender, apagar, hold, pin): [docs/control-app.md](docs/control-app.md).
- Datos en `/home/agent` (EBS `gp3`), snapshot diario DLM con retención 7 días.
- Sin SSH público (puerto 22 cerrado), sin NAT, sin EIP ni endpoints. SSM es el
  único camino de administración; Tailscale está documentado y deshabilitado.
- Runbook completo, recuperación y cambio de runtime en
  [docs/operations.md](docs/operations.md).

## Calidad y pipeline

`make check` ejecuta lo aplicable y avisa si falta una herramienta;
`make check-strict` exige todas. `make test` es alias del gate y `make fmt`
formatea Terraform y Bash. `make runtime-check` corre el contrato de runtimes.

Lee [CLAUDE.md](CLAUDE.md), el [contrato del pipeline](.claude/pipeline/PIPELINE.md)
y la [política de modelos](.claude/pipeline/MODELS.md). Los agentes implementan
solo el plan aprobado en su rama, ejecutan `make check`, commitean y entregan
handoff. El plan se escribe en `.claude/plans/` del worktree (ignorado por git) y
la PR resume su alcance, decisiones, costos y blast radius. Planner/coder/reviewer no publican ni operan AWS, salvo los comentarios
de revisión autorizados. Solo el orquestador publica/mergea bajo los gates.
Desplegar requiere una solicitud explícita independiente del pipeline.

Reinicia la sesión de OpenCode tras añadir agentes para que descubra
`.opencode/agents/`. Los defaults requieren OpenCode V2; consulta MODELS.md para
disponibilidad y fallback.

### Codex

Integración nativa: [instrucciones](AGENTS.md), agentes en `.codex/agents/`,
configuración y reglas en `.codex/`. Abre una sesión nueva en un proyecto de
confianza y pide: “Ejecuta el pipeline para la issue #N usando los agentes
planner, coder y reviewer secuencialmente”. Lee
[CODEX.md](.claude/pipeline/CODEX.md) para modelos, aprobaciones y límites del
sandbox. `python3 scripts/check-codex.py` valida la configuración sin inferencia
(requiere Python 3.11+ y Codex CLI 0.163.0); `make check` lo incluye si están
instalados y `make check-strict` los exige.

Las reglas de comandos de Codex bloquean acciones destructivas; AWS normal,
`terraform apply` y push/PR no tienen prohibiciones generales ni prompts extra
del repo. El sandbox y las aprobaciones del entorno siguen aplicando. Reinicia
la sesión tras cambiar reglas; detalles y límites en
[CODEX.md](.claude/pipeline/CODEX.md#alcance-de-las-restricciones).

### Datos personales

`tests/static/personal-data.bats` falla si un archivo versionado contiene rutas
`/Users/<usuario>`, perfiles AWS que no sean placeholders (`<perfil>`,
`example`), emails reales, account IDs, instance IDs o Function URLs. Use
placeholders en docs y valores ficticios en tests (`123456789012`,
`i-0123456789abcdef0`, `@example.invalid`).

Antes de commitear, configure en este repo el email noreply de GitHub
(Settings → Emails muestra el ID):

```sh
git config user.email '<id>+<usuario>@users.noreply.github.com'
```

## Costos

On-demand `m7g.large` solo mientras corre; sin NAT/EIP/endpoints. EBS y
snapshots se cobran apagado. Presupuesto `agent-host-monthly` con avisos al 80 %
real y 100 % previsto si `alert_email` está configurado. Cifras orientativas y
no contractuales.
