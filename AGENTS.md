# Instrucciones para Codex y otros agentes

Leer CLAUDE.md, `.claude/pipeline/PIPELINE.md` y `.claude/pipeline/MODELS.md`.
Adoptar solo el rol indicado en el prompt (planner, coder, reviewer u orquestador).
Incluir issue, plan, rama, PR y base en cada handoff. El plan es local
(`.claude/plans/`, ignorado por git) y su resumen queda en la PR.
Respetar límites de rol, seguridad AWS/Terraform, costos y máximo una ronda de fix. Ejecutar `make check`
y reportar herramientas omitidas. Reviewer con modelo diferente al coder cuando
sea posible. Solo el orquestador puede push/crear PR/mergear bajo los gates.
Sin rol explícito, actuar como colaborador general sin iniciar ni mergear un
pipeline por cuenta propia. Las instrucciones explícitas del usuario prevalecen.

## Pipeline en Codex

Cuando el usuario pida ejecutar el pipeline para una issue, adopta el rol de
orquestador, lee `.claude/pipeline/CODEX.md` y delega secuencialmente en los
agentes nativos `planner`, `coder` y `reviewer` de `.codex/agents/`.
La petición autoriza esa delegación. Espera y cierra cada hijo antes del siguiente.
No sustituyas subagentes por cambios de rol en la misma conversación.
Incluye todos los datos del handoff y el modelo efectivo del coder para reviewer.
Claude como reviewer se ejecuta mediante `scripts/codex-review.sh` cuando el
usuario lo solicite. Respeta las reglas `.codex/rules/infra.rules` y el sandbox.
Una petición de crear PR o revisar no autoriza merge ni iniciar el flujo completo.
