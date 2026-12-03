# agent-host-infra

Terraform infra for an on-demand AWS VM that hosts coding-agent orchestrators
(Paseo, T3 Code, etc.) with idle auto-shutdown.

## Desarrollo

Lee [CLAUDE.md](CLAUDE.md), el [contrato del pipeline](.claude/pipeline/PIPELINE.md)
y la [política de modelos](.claude/pipeline/MODELS.md).

`make check` ejecuta las verificaciones aplicables y avisa si faltan herramientas.
`make check-strict` exige todas las herramientas aplicables en local. `make test` es alias
del gate local y `make fmt` formatea Terraform y Bash.

Terraform está fijado en `.terraform-version`. No hay workflows de GitHub Actions;
las verificaciones se ejecutan localmente. El apply lo hace el humano.
Los agentes solo preparan cambios.
Reinicia la sesión de OpenCode tras añadir agentes para que descubra
`.opencode/agents/`. Los defaults requieren OpenCode V2; consulta MODELS.md
para disponibilidad y fallback.

## Codex

Integración nativa: [instrucciones](AGENTS.md), agentes en `.codex/agents/`,
configuración y reglas de ejecución en `.codex/`. Abre una sesión nueva en un
proyecto de confianza y pide: “Ejecuta el pipeline para la issue #N usando los
agentes planner, coder y reviewer secuencialmente”.

Lee [CODEX.md](.claude/pipeline/CODEX.md) para modelos, aprobaciones, limitaciones
del sandbox y reviewer Claude opcional. `python3 scripts/check-codex.py` verifica
la configuración y las reglas sin inferencia; requiere Python 3.11+ y Codex CLI
0.163.0 (versión validada). `make check` lo incluye si están instalados;
`make check-strict` los exige.
