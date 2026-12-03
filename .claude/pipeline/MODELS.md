# Modelos del pipeline

| Harness | Planner | Coder | Reviewer |
| --- | --- | --- | --- |
| OpenCode (default) | `opencode/deepseek-v4.1-flash-free` | `opencode/deepseek-v4.1-flash-free` | `opencode/mimo-v2.6-flash-free` |
| Claude Code | `opus` | `sonnet` | `opus` |
| Codex/Paseo | modelo general disponible | modelo general disponible | otro modelo/proveedor; Claude si coder es Codex, o viceversa |

Planner necesita razonamiento fuerte. Reviewer debe usar otra familia que coder
cuando sea posible; en Claude se usa otro tier. No rebajar revisión de seguridad,
planificación o costos por limitaciones del modelo.

## Disponibilidad y fallback

Catálogo gratuito reportado al aprobar el plan: DeepSeek v4.1 Flash Free,
MiMo v2.6 Flash Free y Big Pickle (`opencode/big-pickle`). Es una referencia,
no una garantía de disponibilidad ni precio; comprobar el catálogo del harness
antes de ejecutar. No activar un modelo de pago silenciosamente.

Si el modelo gratis falla, reintentar una vez con otro gratuito disponible y
adecuado al rol (Big Pickle puede ser alternativa para planning). Si falla,
usar Claude solo si está disponible y autorizado; en caso contrario emitir
`BLOCKED — QUESTIONS:`. Registrar modelo efectivo, errores y fallback en la PR.
Mantener reviewer distinto al coder; si resulta imposible, registrar esa
limitación y el motivo en la PR. No declarar independiente una revisión idéntica.

Para cambiar defaults, actualizar esta tabla y `model` en los seis archivos de
`.claude/agents/` y `.opencode/agents/` que correspondan.
