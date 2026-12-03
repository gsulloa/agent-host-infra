# Modelos del pipeline

| Harness | Planner | Coder | Reviewer |
| --- | --- | --- | --- |
| OpenCode (default) | `opencode/deepseek-v4.1-flash-free` | `opencode/deepseek-v4.1-flash-free` | `opencode/mimo-v2.6-flash-free` |
| Claude Code | `opus` | `sonnet` | `opus` |
| Codex nativo | `gpt-6.1-sol` (high) | `gpt-6.1-sol` (high) | `gpt-6-astra` (high); Claude `opus` opcional vía CLI |
| Paseo con Codex | mismos modelos del Codex nativo, si el harness los expone | igual | modelo distinto explícito, o Claude CLI solicitado |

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

Codex nativo usa modelos distintos de OpenAI; no cambia de proveedor mediante
un TOML de agente. Claude es opcional, requiere CLI autenticado y selección
explícita. Ver [integración Codex](CODEX.md). No se garantiza disponibilidad por
cuenta. Si falla el default Codex, informar el error y pedir selección de otro
modelo disponible; no entrar en la cadena de modelos gratis de OpenCode.

Para cambiar defaults, actualizar esta tabla y `model` en los agentes de
`.claude/agents/`, `.opencode/agents/` y `.codex/agents/` que correspondan.
Actualizar también los defaults documentados en CODEX.md y CLAUDE.md.
