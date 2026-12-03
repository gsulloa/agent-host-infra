# agent-host-infra

Terraform infra for an on-demand AWS VM that hosts coding-agent orchestrators
(Paseo, T3 Code, etc.) with idle auto-shutdown.

## Desarrollo

Lee [CLAUDE.md](CLAUDE.md), el [contrato del pipeline](.claude/pipeline/PIPELINE.md)
y la [política de modelos](.claude/pipeline/MODELS.md).

`make check` ejecuta las verificaciones aplicables y avisa si faltan herramientas.
`make check-strict` exige las herramientas aplicables en CI. `make test` es alias
del gate local y `make fmt` formatea Terraform y Bash.

Terraform está fijado en `.terraform-version`. CI no usa credenciales AWS ni
hace plan/apply. El apply lo hace el humano. Los agentes solo preparan cambios.
Reinicia la sesión de OpenCode tras añadir agentes para que descubra
`.opencode/agents/`. Los defaults requieren OpenCode V2; consulta MODELS.md
para disponibilidad y fallback.
