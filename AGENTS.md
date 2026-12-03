# Instrucciones para Codex y otros agentes

Leer CLAUDE.md, `.claude/pipeline/PIPELINE.md` y `.claude/pipeline/MODELS.md`.
Adoptar solo el rol indicado en el prompt (planner, coder, reviewer u orquestador).
Incluir issue, plan, rama, PR y base en cada handoff. Respetar límites de rol,
seguridad AWS/Terraform, costos y máximo una ronda de fix. Ejecutar `make check`
y reportar herramientas omitidas. Reviewer con modelo diferente al coder cuando
sea posible. Solo el orquestador puede push/crear PR/mergear bajo los gates.
Sin rol explícito, actuar como colaborador general sin iniciar ni mergear un
pipeline por cuenta propia. Las instrucciones explícitas del usuario prevalecen.
