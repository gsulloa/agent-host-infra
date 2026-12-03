#!/usr/bin/env python3
"""Validate the repository's Codex configuration and real execpolicy decisions."""
import json
from pathlib import Path
import subprocess
import tomllib

ROOT = Path(__file__).resolve().parents[1]
CONFIG = ROOT / '.codex/config.toml'
RULES = ROOT / '.codex/rules/infra.rules'


def require(condition, message):
    if not condition:
        raise SystemExit(message)


config = tomllib.loads(CONFIG.read_text())
require(config['sandbox_mode'] == 'workspace-write', 'Codex must use workspace-write')
require(config['approval_policy'] == 'on-request', 'Codex must request approvals')
require(config['sandbox_workspace_write']['network_access'] is False, 'Network must be restricted')
require(config['agents']['enabled'] is True, 'Subagents must be enabled')
require(config['agents']['max_concurrent_threads_per_session'] == 1, 'Stages must be sequential')
models = {}
for role in ('planner', 'coder', 'reviewer'):
    agent = tomllib.loads((ROOT / f'.codex/agents/{role}.toml').read_text())
    require(agent['name'] == role, f'Wrong agent name: {role}')
    require(bool(agent['description']), f'Missing description: {role}')
    require('PIPELINE.md' in agent['developer_instructions'], f'Missing contract: {role}')
    require(agent['model_reasoning_effort'] == 'high', f'Wrong reasoning effort: {role}')
    models[role] = agent['model']
    require(f'`{agent["model"]}`' in (ROOT / '.claude/pipeline/MODELS.md').read_text(),
            f'Model absent from MODELS.md: {role}')
    for key in ('sandbox_mode', 'approval_policy', 'model_provider', 'mcp_servers'):
        require(key not in agent, f'Unsupported per-agent control: {role}/{key}')
require(models['coder'] != models['reviewer'], 'Reviewer must differ from coder')

cases = [
    (['terraform', 'apply', '-auto-approve'], 'forbidden'),
    (['terraform', 'destroy'], 'forbidden'),
    (['terraform', 'state', 'rm', 'resource'], 'forbidden'),
    (['terraform', 'import', 'resource', 'id'], 'forbidden'),
    (['terraform', 'taint', 'resource'], 'forbidden'),
    (['terraform', 'force-unlock', 'id'], 'forbidden'),
    (['aws', 'sts', 'get-caller-identity'], 'forbidden'),
    (['git', 'push', '--force', 'origin', 'feature'], 'forbidden'),
    (['git', 'push', '--force-with-lease', 'origin', 'feature'], 'forbidden'),
    (['git', 'push', '-f', 'origin', 'feature'], 'forbidden'),
    (['git', 'push', 'origin', 'main'], 'forbidden'),
    (['git', 'push', 'origin', 'HEAD:main'], 'forbidden'),
    (['git', 'push', 'origin', 'HEAD:refs/heads/main'], 'forbidden'),
    (['git', 'reset', '--hard'], 'forbidden'),
    (['gh', 'release', 'create', 'v1'], 'forbidden'),
    (['git', 'push', '-u', 'origin', 'feat/1-example'], 'prompt'),
    (['gh', 'pr', 'merge', '2', '--squash'], 'prompt'),
    (['terraform', 'fmt', '-check', '-recursive'], None),
    (['terraform', 'init', '-backend=false'], None),
    (['terraform', 'validate'], None),
    (['make', 'check'], None),
    (['gh', 'pr', 'view', '2'], None),
]
for command, expected in cases:
    result = subprocess.run(
        ['codex', 'execpolicy', 'check', '--rules', str(RULES), '--', *command],
        cwd=ROOT, check=True, capture_output=True, text=True, timeout=30,
    )
    decision = json.loads(result.stdout).get('decision')
    require(decision == expected, f'{command}: expected {expected}, got {decision}')
print(f'Codex config: 3 roles valid; {len(cases)} policy checks passed')
