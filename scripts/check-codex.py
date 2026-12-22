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
    (['terraform', 'apply'], None),
    (['terraform', 'apply', 'reviewed.tfplan'], None),
    (['terraform', 'apply', '-destroy'], 'forbidden'),
    (['terraform', 'destroy'], 'forbidden'),
    (['terraform', 'state', 'rm', 'resource'], 'forbidden'),
    (['terraform', 'state', 'mv', 'old', 'new'], 'forbidden'),
    (['terraform', 'state', 'push', 'state.json'], 'forbidden'),
    (['terraform', 'state', 'replace-provider', 'old', 'new'], 'forbidden'),
    (['terraform', 'workspace', 'delete', 'prod'], 'forbidden'),
    (['terraform', 'state', 'list'], None),
    (['terraform', 'state', 'show', 'resource'], None),
    (['terraform', 'import', 'resource', 'id'], None),
    (['terraform', 'untaint', 'resource'], None),
    (['terraform', 'taint', 'resource'], 'forbidden'),
    (['terraform', 'force-unlock', 'id'], 'forbidden'),
    (['aws', 'sts', 'get-caller-identity', '--profile', 'example-profile'], None),
    (['aws', 'ec2', 'describe-instances'], None),
    (['aws', 'ec2', 'start-instances', '--instance-ids', 'i-example'], None),
    (['aws', 'ec2', 'stop-instances', '--instance-ids', 'i-example'], None),
    (['aws', 'ssm', 'put-parameter', '--name', '/example'], None),
    (['aws', 'ec2', 'terminate-instances'], 'forbidden'),
    (['aws', 'ec2', 'delete-volume'], 'forbidden'),
    (['aws', 'ec2', 'delete-snapshot'], 'forbidden'),
    (['aws', 's3', 'rm', 's3://example/key'], 'forbidden'),
    (['aws', 's3', 'rb', 's3://example'], 'forbidden'),
    (['aws', 's3api', 'delete-bucket'], 'forbidden'),
    (['aws', 's3api', 'delete-object'], 'forbidden'),
    (['aws', 's3api', 'delete-objects'], 'forbidden'),
    (['aws', 'kms', 'schedule-key-deletion'], 'forbidden'),
    (['aws', 'ssm', 'delete-parameter'], 'forbidden'),
    (['aws', 'ssm', 'delete-parameters'], 'forbidden'),
    (['git', 'push', '--force', 'origin', 'feature'], 'forbidden'),
    (['git', 'push', '--force-with-lease', 'origin', 'feature'], 'forbidden'),
    (['git', 'push', '-f', 'origin', 'feature'], 'forbidden'),
    (['git', 'push', 'origin', 'main'], None),
    (['git', 'push', 'origin', 'HEAD:main'], None),
    (['git', 'push', 'origin', 'HEAD:refs/heads/main'], None),
    (['git', 'reset', '--hard'], 'forbidden'),
    (['gh', 'release', 'delete', 'v1'], 'forbidden'),
    (['gh', 'release', 'create', 'v1'], None),
    (['git', 'push', '-u', 'origin', 'feat/1-example'], None),
    (['gh', 'pr', 'create'], None),
    (['gh', 'pr', 'ready', '2'], None),
    (['gh', 'pr', 'merge', '2', '--squash'], None),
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
