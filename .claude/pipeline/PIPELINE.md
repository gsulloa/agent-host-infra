# Contrato de orquestación

Base: `main`. Etapas secuenciales: issue → planner → coder → orquestador
(push + PR draft) → reviewer → [una ronda de fix] → reviewer re-verifica →
PR ready → merge del orquestador. Nunca trabajar ni commitear en main.
Una rama por issue: `feat/<issue>-<slug>`, `fix/` o `chore/`.

## Handoff obligatorio

Cada prompt incluye: rol, URL y texto de issue, ruta del plan local, rama de trabajo,
base `main`, URL de PR (o `pendiente`), modelo, etapa, número de ronda y
resultados previos. Los subagentes leen CLAUDE.md, este contrato y MODELS.md.
No delegar etapas concurrentemente ni asumir contexto heredado.

- OpenCode V2: herramienta `subagent`, agente planner/coder/reviewer. En harnesses
  V1 que expongan `task`: `task(subagent_type="planner"|"coder"|"reviewer", prompt=...)`.
- Claude Code: `Task(subagent_type="planner"|"coder"|"reviewer", prompt=...)`.
- Codex: agentes nativos `.codex/agents/*.toml`; invocación y controles en
  [CODEX.md](CODEX.md). Delegación secuencial, cerrando cada hijo al terminar.
- Paseo/otros: rol explícito y modelo elegido en el prompt; reviewer distinto
  del coder según MODELS.md. Si no permite delegar o seleccionar otro modelo,
  emitir BLOCKED — QUESTIONS:; no simular revisión independiente.

## Gates automáticos

- **G1 — plan:** issue y alcance claros, plan local en `.claude/plans/<issue>-<slug>.md`
  (ignorado por git, nunca se commitea), riesgos IAM/SG/secretos, costo, archivos,
  comprobaciones, criterios de aceptación y sección `## Resumen para la PR`.
  Planner devuelve `PLAN: READY` y ruta; el orquestador comprueba el contenido.
- **G2 — PR:** coder implementa el plan, corre `make check`, informa omisiones y
  crea commits en su rama sin incluir el plan. No push ni PR. El orquestador revisa
  diff, confirma ausencia de secretos/state y de `.claude/plans/`, pushea y crea
  PR draft con issue, resumen del plan, pruebas, herramientas omitidas, riesgos y
  modelos/fallback usados.
- **G3 — hallazgos:** reviewer inspecciona el diff completo, la issue, el plan local
  y el resumen del plan en la PR, ejecuta `make check-strict` local y comenta
  evidencias en la PR con severidad y archivo/línea.
  Termina con `VERDICT: WORKS` o `VERDICT: NEEDS_FIX`. Con NEEDS_FIX se permite
  exactamente una ronda de coder y una re-verificación del reviewer. El veredicto
  anterior caduca con cualquier nuevo commit; revisar el HEAD nuevo.
- **G4 — cierre:** con `VERDICT: WORKS` sobre el HEAD actual y `make check-strict` local verde
  sobre ese mismo HEAD, el
  orquestador marca ready. Confirma que la PR no es draft y tiene base main antes
  de `gh pr merge --squash --delete-branch`. Subagentes nunca mergean.

Solo detenerse con `BLOCKED — QUESTIONS:` seguido del bloqueo concreto y la
información necesaria. Si la única ronda de fix no resuelve los hallazgos, emitir
ese bloqueo y dejar la PR draft; nunca ampliar el límite automáticamente.
Fallas de verificación local y conflictos consumen la misma ronda si requieren cambios de código.
Si la PR ya estaba ready y cambia HEAD, devolverla a draft y revalidar los gates.
No interpretar `make check` con herramientas omitidas como sustituto del gate
local estricto. No hay workflows de GitHub Actions ni se requiere CI remota.

Cuando exista una sub-issue gestionada por orchestration-issues, el orquestador
publica allí checkpoints de plan, rama/PR, review/fix y cierre; enlaza artefactos,
HEAD y pruebas. No inventar sub-issues ni marcar resuelta antes del merge.

## Registro del plan

El plan es un archivo de trabajo local: `.claude/plans/` está en `.gitignore` y
planner, coder y reviewer lo leen desde el worktree compartido de la issue.
Nadie lo agrega al índice (tampoco con `git add -f`); `make check-strict` falla
si hay planes versionados. El registro durable es el cuerpo de la PR: el
orquestador copia la sección `## Resumen para la PR` del plan bajo
`## Resumen del plan` y la actualiza si la ronda de fix cambia alcance o
decisiones. El resumen no incluye rutas locales, IDs de cuenta, perfiles AWS,
emails ni secretos.

## Invariantes

Nunca force-push ni reset --hard. Planner, coder y reviewer no ejecutan
operaciones AWS ni Terraform mutante. Un despliegue no forma parte implícita del
pipeline: el colaborador general o el orquestador solo lo ejecutan si el usuario
lo solicita expresamente, con perfil/cuenta verificados y plan revisado.
No aplicar planes con eliminación o reemplazo de recursos; las acciones
destructivas, la reescritura de state y force-unlock requieren intervención humana.
Una regla ausente no amplía el rol ni autoriza publicar sin los gates.
No reducir planificación, análisis de blast radius (IAM, SG, secretos) ni
la envolvente de costo para ahorrar tokens o usar modelos gratuitos.
Los permisos son defensa adicional: shell puede ejecutar código arbitrario;
los agentes también deben cumplir el contrato, sin wrappers para eludirlo.
