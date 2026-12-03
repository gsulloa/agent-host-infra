# agent-host-infra

Terraform y Bash para una VM AWS bajo demanda que hospeda orquestadores de agentes,
con apagado por inactividad. Conversación y planes en español; código claro.

Leer `.claude/pipeline/PIPELINE.md` y `.claude/pipeline/MODELS.md` antes de actuar.
Base main; trabajar en rama por issue. Planner planifica, coder implementa y
commitea, reviewer verifica y comenta; solo el orquestador hace push/PR/merge.
Merge squash solo con WORKS, make check-strict verde sobre HEAD actual y PR ready.
Una ronda de fix y una re-verificación. Bloqueos: `BLOCKED — QUESTIONS:`.

## Comandos

- `make check` / `make test`: gate local; informa herramientas ausentes.
- `make check-strict`: gate local estricto; herramientas requeridas ausentes son error.
- `make fmt`: formatea Terraform y scripts Bash con herramientas instaladas.

Modelos: OpenCode DeepSeek v4.1 Flash Free para planner/coder y MiMo v2.6 Flash
Free para reviewer; Claude opus/sonnet/opus. Codex gpt-6.1-sol para planner/coder
y gpt-6-astra para reviewer (high); Claude opus opcional mediante CLI solicitado.
MODELS.md es la fuente de verdad. Ver `.claude/pipeline/CODEX.md` para Codex.

## Seguridad y costos

Ningún secreto en repo, tfvars, planes o state; usar SSM/entorno. No incluir
credenciales de producción. No ejecutar terraform apply/destroy/state/import,
taint/force-unlock ni operaciones AWS. Los agentes proponen; el humano hace apply.
Sin ingress en security groups; IMDSv2 obligatorio; IAM de mínimo privilegio;
cifrado y prevent_destroy donde corresponda. Sin NAT, EIP ni recursos siempre
encendidos. Cada plan explica costos, apagado y blast radius IAM/SG/secretos.
Nunca force-push, push directo a main, reset --hard ni publicar releases.
No modificar controles de seguridad para conseguir que una comprobación pase.
