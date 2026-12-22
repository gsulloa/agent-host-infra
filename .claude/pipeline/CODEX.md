# Pipeline en Codex

## Arranque

Requiere un cliente local con agentes personalizados TOML (validado con CLI
0.163.0), `gh` autenticado y las herramientas del gate. Confía en el proyecto
cuando Codex lo solicite y abre una sesión nueva tras actualizar `.codex/`.
No cambies la configuración global ni desactives requisitos administrados.

Desde la raíz, inicia Codex normalmente (`codex`) y pide:

```text
Ejecuta el pipeline para la issue #<numero>. Actúa como orquestador y delega
secuencialmente en planner, coder y reviewer. No mergees sin los gates G1–G4.
```

AGENTS.md activa este procedimiento; `.codex/agents/*.toml` registra los roles.
`.codex/config.toml` habilita agentes, permite un solo hijo abierto y usa
workspace-write, red restringida y aprobaciones on-request. Una política del
cliente o administrada puede imponer controles superiores.

## Ejecución por el orquestador

1. Lee PIPELINE.md y MODELS.md; obtén la issue con `gh issue view`. Confirma main
   como base y un árbol limpio; si hay cambios ajenos, no los sobrescribas.
   Crea una rama de issue desde main actualizado. No crees una PR duplicada.
2. Delega en el agente nativo **planner** con el handoff completo del contrato.
   Espera su resultado, revisa el plan local y aplica G1. Cierra el hijo terminado.
3. Delega en **coder** con ese plan aprobado; el plan no se commitea. Espera
   commits y pruebas; cierra el hijo. Aplica G2 y crea la PR draft desde el
   orquestador con el resumen del plan en el cuerpo.
4. Delega en **reviewer** con la URL, HEAD, diff, issue, ruta del plan local y
   modelo efectivo del coder. Espera la revisión y su comentario. Cierra el hijo
   al terminar.
   Usa solo resultados con HEAD explícito; no inventes un comentario o veredicto.
5. Con NEEDS_FIX, delega una sola ronda a coder y una re-verificación a reviewer,
   siempre secuencialmente y con los mismos handoffs. El orquestador publica los
   commits nuevos. Si sigue fallando, deja draft y emite BLOCKED — QUESTIONS:.
6. Aplica G4 sobre HEAD actual. Solo el orquestador marca ready y mergea, y solo
   cuando el usuario haya autorizado ejecutar el flujo completo. Una petición
   limitada a crear PR o revisar no autoriza merge.

Si el harness de Paseo/Codex no expone nombres de agentes personalizados, usa su
herramienta de delegación con el contenido del TOML como instrucciones y selecciona
el modelo de MODELS.md explícitamente. No simules etapas en la misma conversación.
Si no permite delegar o seleccionar un reviewer distinto, emite
`BLOCKED — QUESTIONS:` e indica la capacidad que falta.

## Modelos y reviewer Claude opcional

Default nativo: planner/coder `gpt-6.1-sol`, reviewer `gpt-6-astra`, todos con
razonamiento high. Confirma disponibilidad en el cliente/cuenta antes de ejecutar.
Si falla un modelo, no sustituyas por otro ni habilites facturación sin anotarlo;
aplica MODELS.md. Si se cambia el modelo del coder y coincide con reviewer,
selecciona otro disponible o bloquea. Son modelos distintos del mismo proveedor.

Cuando el usuario pida Claude como reviewer y disponga de Claude CLI autenticado,
el orquestador escribe el handoff completo en un archivo temporal y ejecuta:

```bash
bash scripts/codex-review.sh /ruta/temporal/handoff.md
```

El adaptador usa el agente Claude reviewer con opus y herramientas de lectura,
GitHub y gate limitadas. No utiliza bypass de permisos; fallos de auth, modelo o
permisos se devuelven al orquestador. No hace fallback silencioso a OpenAI.
El prompt debe incluir issue, plan, rama, base main, PR, HEAD, modelo coder y ronda.
El orquestador verifica el comentario real y el veredicto contra HEAD antes de G4.
Si Claude no está instalado/autenticado, emitir BLOCKED — QUESTIONS: o usar el
reviewer nativo solo si el usuario acepta ese cambio.

## Alcance de las restricciones

Los agentes heredan sandbox, aprobaciones y proveedor del padre. Las instrucciones
prohíben a planner/reviewer editar código; sus TOML no crean sandboxes por rol.
Las reglas `.codex/rules/infra.rules` bloquean solo prefijos destructivos:
Terraform destroy/taint/force-unlock, apply -destroy, reescritura de state y
eliminación de workspaces; eliminación de instancias, volúmenes, snapshots,
objetos/buckets S3, llaves KMS y parámetros SSM; force-push, reset --hard y
eliminación de releases. No hay reglas adicionales de prompt para push o PR,
ni prohibiciones generales de AWS, apply, import o consultas del state.
El sandbox, las aprobaciones del cliente y los requisitos administrados siguen
vigentes; ninguna ausencia de regla autoriza una acción por sí sola.

No distinguen roles, no son filtros universales de argv y no controlan código
indirecto ni comandos ya permitidos dentro del sandbox. La lista no cubre todos
los servicios AWS ni todas las posiciones de flags. Un apply normal también
puede destruir recursos: revisar el plan completo y no aplicar eliminaciones o
reemplazos. No son equivalentes a una frontera de seguridad.
No usar aliases, `git -C`, `terraform -chdir`, wrappers o scripts para saltarse
las prohibiciones. Para un despliegue solicitado, usar únicamente el perfil y
cuenta autorizados; no imprimir ni versionar credenciales.

Tras cambiar las reglas, reiniciar Codex para que las cargue. Esta política no
modifica la configuración global ni los permisos de Claude/OpenCode. Una sesión
con aprobaciones deshabilitadas o restricciones superiores puede seguir
rechazando operaciones; no intentar evadir esos controles.

## Comprobaciones de configuración

`make check` incluye sintaxis Bash. Para validar configuración Codex sin inferencia:

```bash
python3 scripts/check-codex.py
```

El chequeo exige Python 3.11+ y Codex CLI, parsea TOML, compara modelos/roles y
valida decisiones reales de execpolicy. Se ejecuta localmente, sin GitHub Actions.
No necesita tokens
LLM ni credenciales AWS. Un smoke test de configuración no sustituye una ejecución
real de las tres etapas; no se afirma que la autenticación o disponibilidad de
modelos haya sido validada solo por parsear archivos.

Referencias oficiales: [agentes](https://learn.chatgpt.com/docs/agent-configuration/subagents),
[configuración](https://learn.chatgpt.com/docs/config-file/config-reference) y
[reglas](https://learn.chatgpt.com/docs/agent-configuration/rules).
