# Development

How changes are made and verified. Contributor instructions for agents live in
[CLAUDE.md](../CLAUDE.md) and [AGENTS.md](../AGENTS.md) (in Spanish).

## Requirements

The full gate needs Terraform 1.11.x, `bats`, `shellcheck`, `shfmt`, `tflint`,
`trivy`, `checkov`, `gitleaks`, `rg` (ripgrep) and `jq` (used by the tests),
`make`, `node` (control app DOM test), `python3` (handler tests, scanners and
Codex validation, Python 3.11+) and the `codex` CLI (validates `.codex/`).
`make check` warns about missing tools and skips their checks;
`make check-strict` fails if any is missing.

The gate tools are pinned (exact version and sha256 per platform in
[host/versions.env](../host/versions.env), checkov's wheels in
[host/gate/checkov-requirements.txt](../host/gate/checkov-requirements.txt)) so
the host and the Mac run the same checks. `make gate-tools` installs them under
`${XDG_DATA_HOME:-~/.local/share}/agent-host-gate` (override with
`AGENT_HOST_GATE_PREFIX`) without sudo; on the host, `make provision` installs
them in `/opt/agent-host-gate`. The gate puts that `bin/` first in `PATH` and
checks every version before running: `make check-strict` fails with the tool,
the version found and the pinned one; `make check` only warns. Supported
platforms are Linux amd64/arm64 and macOS arm64; each download is verified
against its pinned sha256 before it is extracted, and checkov is installed from
hash-locked wheels only (never built from source). To upgrade a tool, change
its version and hashes together in `host/versions.env` (and regenerate the
checkov lock with the command in its header). `make` and `ripgrep` come from
apt on the host.

The gate is read-only: terraform runs with `-lockfile=readonly` on the roots that
version a lock (module locks are ignored), trivy uses the checks embedded in its
version and checkov downloads nothing. `make check-strict` fails if it leaves
changes in the working tree. `zsh` is optional: when
installed, the tests also run the documented secret helpers in it. The gate also
runs `terraform test` in modules with `tests/*.tftest.hcl` and an offline plan
with the locked provider (`tests/terraform`); no extra tools are needed.

## Commands

| Command | What it does |
| --- | --- |
| `make check` / `make test` | Run every applicable check with the installed tools |
| `make check-strict` | Same, but missing required tools are an error; the merge gate |
| `make gate-tools` | Install the pinned gate tools in a user prefix (no sudo) |
| `make fmt` | Format Terraform and Bash with the installed tools |
| `make runtime-check` | Runtime contract tests and each adapter's own tests |

What each test suite covers: [tests/README.md](../tests/README.md). There are
no GitHub Actions workflows; the gate is local.

## Agent pipeline

Work is driven by GitHub issues and the pipeline described in
[PIPELINE.md](../.claude/pipeline/PIPELINE.md), with models defined in
[MODELS.md](../.claude/pipeline/MODELS.md) (both in Spanish):

1. **Planner** reads the issue and the code and writes a local plan in
   `.claude/plans/` (ignored by Git): scope, files, tests, acceptance, IAM,
   security group and secrets blast radius, cost and shutdown.
2. **Coder** implements the plan on the issue branch, runs `make check`, reports
   skipped tools and commits. It never pushes.
3. **Orchestrator** reviews the diff, confirms there are no secrets, state or
   plans in it, pushes and opens a draft pull request with the plan summary.
4. **Reviewer**, on a different model when possible, inspects the full diff,
   runs `make check-strict` and comments findings with severity, ending with a
   "works" or "needs fix" verdict.
5. At most one fix round and one re-verification. The orchestrator marks the
   pull request ready and squash-merges only with a "works" verdict and a green
   strict gate on the current head.

Planner, coder and reviewer never operate AWS or run mutating Terraform.
Deploying requires an explicit, separate request from the user.

Role definitions exist for Claude Code (`.claude/agents/`), Codex
(`.codex/agents/`) and OpenCode (`.opencode/agents/`); a test keeps their
instructions identical. Restart an OpenCode session after adding agents so it
discovers them; the defaults need OpenCode V2.

### Codex

Native integration: [AGENTS.md](../AGENTS.md), agents in `.codex/agents/`,
configuration and command rules in `.codex/`. Open a new session in a trusted
project and ask: "Run the pipeline for issue #N using the planner, coder and
reviewer agents sequentially". [CODEX.md](../.claude/pipeline/CODEX.md) covers
models, approvals and sandbox limits. `python3 scripts/check-codex.py`
validates the configuration without inference (Python 3.11+ and Codex CLI
0.163.0); `make check` runs it when both are installed and `make check-strict`
requires them.

Codex command rules block destructive operations (Terraform destroy, state
rewrites, taint, force-unlock, deleting persistent AWS resources, force-push and
hard reset). Ordinary AWS commands, `terraform apply` and push or pull request
commands have no extra repository rule; the sandbox and environment approvals
still apply. Restart the session after changing rules; see
[CODEX.md](../.claude/pipeline/CODEX.md#alcance-de-las-restricciones).

## Personal data guard

`tests/static/personal-data.bats` fails when a tracked file contains local home
paths, AWS profiles that are not placeholders (`<profile>`, `example`), real
email addresses, account IDs, instance IDs or Lambda Function URLs. Use
placeholders in docs and fictitious values in tests (`123456789012`,
`i-0123456789abcdef0`, `@example.invalid`). `tests/static/private-refs.bats`
keeps private organization names out of tracked files, and
`tests/static/md-links.bats` checks every relative Markdown link and anchor.

Before committing, configure your GitHub noreply email in this repository
(GitHub Settings, Emails shows the ID):

```sh
git config user.email '<id>+<username>@users.noreply.github.com'
```
