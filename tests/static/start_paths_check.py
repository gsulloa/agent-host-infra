#!/usr/bin/env python3
"""Inventory of every direct StartInstances call (#61).

With volume parking the instance has no volumes while it is stopped, so every
start must go through the restore state machine. This check fails when any
code path outside the allowlist below calls StartInstances, or when an allowed
one is reachable with volume parking on.

Usage: start_paths_check.py <repo root>. Prints "file:line: reason" and exits
1 on any finding. Standard library only.
"""

import ast
import re
import sys
from pathlib import Path

PATTERN = re.compile(r"start[-_]?instances", re.IGNORECASE)
SCAN_DIRS = ("bin", "lambda", "host", "modules", "envs", "scripts")
SKIP_PARTS = {".terraform", "__pycache__"}
SKIP_PREFIXES = ("lambda/parking/", "modules/parking/")
# Lists denied commands to prove the Codex rules block them; never executes them.
SKIP_FILES = {"scripts/check-codex.py"}

CONTROL_ACTIONS = (
    'actions   = var.volume_parking_enabled ? ["ec2:StopInstances"] : '
    '["ec2:StartInstances", "ec2:StopInstances"]'
)
DYNAMIC_FOR_EACH = "for_each = var.volume_parking_enabled ? [] : [1]"

findings = []


def fail(path, line, reason):
    findings.append("%s:%s: %s" % (path, line, reason))


def read_lines(root, rel):
    return (root / rel).read_text(encoding="utf-8").splitlines()


def code_hits(lines, rel):
    """Lines (1-based) that mention StartInstances outside comments and descriptions."""
    hits = []
    for number, line in enumerate(lines, 1):
        stripped = line.strip()
        if stripped.startswith(("#", "//")):
            continue
        if rel.endswith(".tf") and stripped.startswith("description"):
            continue
        if PATTERN.search(line):
            hits.append(number)
    return hits


# --- Python --------------------------------------------------------------


def docstring_nodes(tree):
    nodes = set()
    for node in ast.walk(tree):
        if isinstance(node, (ast.Module, ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            body = node.body
            if body and isinstance(body[0], ast.Expr) and isinstance(body[0].value, ast.Constant):
                nodes.add(id(body[0].value))
    return nodes


def call_name(node):
    func = node.func
    if isinstance(func, ast.Attribute):
        return func.attr
    if isinstance(func, ast.Name):
        return func.id
    return ""


def enclosing(tree, target):
    """Name of the innermost function containing the node, or ''."""
    best = ""
    for node in ast.walk(tree):
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            if node.lineno <= target.lineno <= node.end_lineno:
                best = node.name
    return best


def check_python(root, rel, allowed):
    """allowed: {function name: expected count of start_instances calls}."""
    source = (root / rel).read_text(encoding="utf-8")
    tree = ast.parse(source)
    docs = docstring_nodes(tree)
    seen = {}
    for node in ast.walk(tree):
        if isinstance(node, ast.Call) and PATTERN.search(call_name(node)):
            fn = enclosing(tree, node)
            seen[fn] = seen.get(fn, 0) + 1
            if fn not in allowed:
                fail(rel, node.lineno, "direct StartInstances call in %r" % fn)
        elif isinstance(node, ast.Constant) and isinstance(node.value, str) and id(node) not in docs:
            if PATTERN.search(node.value):
                fail(rel, node.lineno, "StartInstances string outside the allowlist")
    for fn, count in allowed.items():
        if seen.get(fn, 0) != count:
            fail(rel, 1, "expected %d StartInstances call(s) in %s, found %d" % (count, fn, seen.get(fn, 0)))
    return tree


def calls_of(tree, name):
    return [n for n in ast.walk(tree) if isinstance(n, ast.Call) and call_name(n) == name]


def terminates_with(body, kind):
    return bool(body) and isinstance(body[-1], kind)


def check_start_py(root):
    rel = "lambda/start.py"
    tree = check_python(root, rel, {"_start_direct": 1})
    calls = calls_of(tree, "_start_direct")
    if len(calls) != 1:
        fail(rel, 1, "expected one call to _start_direct, found %d" % len(calls))
        return
    call = calls[0]
    if enclosing(tree, call) != "handler":
        fail(rel, call.lineno, "_start_direct must be called from handler")
    handler = next((n for n in ast.walk(tree) if isinstance(n, ast.FunctionDef) and n.name == "handler"), None)
    guards = [
        n
        for n in (handler.body if handler else [])
        if isinstance(n, ast.If)
        and isinstance(n.test, ast.Name)
        and n.test.id == "arn"
        and any(isinstance(x, ast.Return) for x in ast.walk(n))
        and n.end_lineno < call.lineno
    ]
    if not guards:
        fail(rel, call.lineno, "_start_direct must come after an `if arn:` block that returns")


def check_ops_py(root):
    rel = "lambda/control/ops.py"
    tree = check_python(root, rel, {"start_direct": 1})
    # The parking paths (start_restore and the rest of ops) must never fall back
    # to the direct start, even by reference: only app._start may call it.
    for node in ast.walk(tree):
        name = node.id if isinstance(node, ast.Name) else node.attr if isinstance(node, ast.Attribute) else ""
        if name == "start_direct" or (isinstance(node, ast.Constant) and node.value == "start_direct"):
            fail(rel, node.lineno, "start_direct referenced inside ops.py (parking paths must not fall back to it)")


def check_app_py(root):
    rel = "lambda/control/app.py"
    tree = check_python(root, rel, {})
    calls = calls_of(tree, "start_direct")
    for path in sorted((root / "lambda/control").glob("*.py")):
        if path.name in ("app.py", "ops.py"):
            continue
        other = ast.parse(path.read_text(encoding="utf-8"))
        for node in calls_of(other, "start_direct"):
            fail("lambda/control/" + path.name, node.lineno, "start_direct called outside app.py")
    if len(calls) != 1:
        fail(rel, 1, "expected one call to start_direct, found %d" % len(calls))
        return
    call = calls[0]
    if enclosing(tree, call) != "_start":
        fail(rel, call.lineno, "start_direct must be called from _start")
    start = next((n for n in ast.walk(tree) if isinstance(n, ast.FunctionDef) and n.name == "_start"), None)
    guards = [
        n
        for n in (start.body if start else [])
        if isinstance(n, ast.If)
        and ast.unparse(n.test) == "cfg['parking_arn']"
        and terminates_with(n.body, ast.Raise)
        and n.end_lineno < call.lineno
    ]
    if not guards:
        fail(rel, call.lineno, "start_direct must come after an `if cfg['parking_arn']:` block that ends in raise")


# --- Bash ----------------------------------------------------------------


def function_range(lines, name):
    start = next((i for i, line in enumerate(lines) if line == name + "() {"), None)
    if start is None:
        return None
    end = next((i for i in range(start + 1, len(lines)) if lines[i] == "}"), None)
    return (start, end) if end is not None else None


def check_cli(root):
    rel = "bin/agent-host"
    lines = read_lines(root, rel)
    hits = code_hits(lines, rel)
    direct = function_range(lines, "start_instance_direct")
    start = function_range(lines, "cmd_start")
    if direct is None or start is None:
        fail(rel, 1, "start_instance_direct or cmd_start not found")
        return
    inside = [n for n in hits if direct[0] < n - 1 < direct[1]]
    if len(hits) != 1 or len(inside) != 1:
        for number in hits:
            if number not in inside:
                fail(rel, number, "direct start-instances outside start_instance_direct")
        if len(inside) != 1:
            fail(rel, direct[0] + 1, "expected exactly one start-instances call in start_instance_direct")
    refs = [
        i
        for i, line in enumerate(lines)
        if "start_instance_direct" in line and not line.strip().startswith("#")
    ]
    if len(refs) != 2:
        fail(rel, 1, "start_instance_direct must appear exactly twice (definition and one call)")
        return
    call = [i for i in refs if i != direct[0]][0]
    if not start[0] < call < start[1]:
        fail(rel, call + 1, "start_instance_direct must be called from cmd_start")
        return
    body = lines[start[0] : start[1]]
    markers = [
        "resolve_start_mode",
        'if [[ -n "$PARKING_ARN" ]]; then',
        "start_via_restore",
        "elif",
        "start_instance_direct",
    ]
    position = -1
    for marker in markers:
        found = next((i for i, line in enumerate(body) if i > position and marker in line), None)
        if found is None:
            fail(rel, start[0] + 1, "cmd_start is missing %r in the expected order" % marker)
            return
        position = found


# --- Terraform -----------------------------------------------------------


def block_around(lines, index, opener):
    """(start, end) 0-based of the nearest enclosing block opened by `opener`."""
    start = None
    for i in range(index, -1, -1):
        if re.match(opener, lines[i]):
            start = i
            break
    if start is None:
        return None
    depth = 0
    for i in range(start, len(lines)):
        depth += lines[i].count("{") - lines[i].count("}")
        if depth == 0:
            return (start, i) if start <= index <= i else None
    return None


def check_remote_start_tf(root):
    rel = "modules/remote_start/main.tf"
    lines = read_lines(root, rel)
    hits = code_hits(lines, rel)
    if len(hits) != 1:
        fail(rel, 1, "expected one ec2:StartInstances line, found %d" % len(hits))
        return
    if '"ec2:StartInstances"' not in lines[hits[0] - 1]:
        fail(rel, hits[0], "unexpected StartInstances mention")
        return
    block = block_around(lines, hits[0] - 1, r'^\s*dynamic "statement" \{')
    if block is None or not any(line.strip() == DYNAMIC_FOR_EACH for line in lines[block[0] : block[1] + 1]):
        fail(rel, hits[0], "ec2:StartInstances must live in a dynamic statement gated by `%s`" % DYNAMIC_FOR_EACH)


def check_control_tf(root):
    rel = "modules/control_app/iam.tf"
    lines = read_lines(root, rel)
    hits = code_hits(lines, rel)
    if len(hits) != 1 or lines[hits[0] - 1].strip() != CONTROL_ACTIONS:
        fail(rel, hits[0] if hits else 1, "ec2:StartInstances must only appear in the gated StartStopInstance actions")


def top_block(lines, header):
    """Lines of the top-level block whose first line starts with `header`."""
    start = next((i for i, line in enumerate(lines) if line.startswith(header)), None)
    if start is None:
        return None
    end = next((i for i in range(start + 1, len(lines)) if lines[i].startswith("}")), len(lines) - 1)
    return lines[start : end + 1]


def require(rel, block, needle, reason):
    if block is None or not any(needle in line for line in block):
        fail(rel, 1, reason)


def check_wiring(root):
    """Restore IAM scope, Lambda environments and the prod wiring behind the flag."""
    env_gate = "var.volume_parking_enabled ? { PARKING_STATE_MACHINE_ARN = var.parking_state_machine_arn } : {},"
    for rel in ("modules/remote_start/main.tf", "modules/control_app/iam.tf"):
        block = top_block(read_lines(root, rel), 'resource "aws_iam_role_policy" "parking" {')
        require(rel, block, "count = var.volume_parking_enabled ? 1 : 0", "parking policy must be gated by the flag")
        require(rel, block, '"states:ListExecutions", "states:StartExecution"', "parking policy actions changed")
        require(rel, block, "Resource = var.parking_state_machine_arn", "parking policy must be scoped to the state machine")
        for line in block or []:
            if re.search(r'states:\*|"\*"|DescribeExecution|StopExecution|ec2:', line):
                fail(rel, 1, "parking policy grants more than the restore calls: %s" % line.strip())
    for rel in ("modules/remote_start/main.tf", "modules/control_app/main.tf"):
        lines = read_lines(root, rel)
        require(rel, lines, env_gate, "PARKING_STATE_MACHINE_ARN must be set only with the flag")
        require(rel, lines, "variables = merge(", "Lambda environment must merge the gated parking variable")
    rel = "envs/prod/main.tf"
    lines = read_lines(root, rel)
    for module in ("remote_start", "control_app"):
        block = top_block(lines, 'module "%s" {' % module)
        require(rel, block, "volume_parking_enabled    = var.enable_volume_parking", "%s must receive the flag" % module)
        require(rel, block, "parking_state_machine_arn = one(module.parking[*].state_machine_arn)", "%s must receive the state machine" % module)
    block = top_block(lines, 'resource "aws_ssm_parameter" "parking_state_machine_arn" {')
    require(rel, block, "count = var.enable_volume_parking ? 1 : 0", "parking_state_machine_arn parameter must be gated by the flag")
    require(rel, block, 'name  = "/agent-host/config/parking_state_machine_arn"', "parking_state_machine_arn parameter name changed")
    require(rel, block, 'type  = "String"', "parking_state_machine_arn parameter must be a String")


# --- Everything else -----------------------------------------------------

HANDLED = {
    "bin/agent-host",
    "lambda/start.py",
    "lambda/control/ops.py",
    "modules/remote_start/main.tf",
    "modules/control_app/iam.tf",
}


def scan_others(root):
    for directory in SCAN_DIRS:
        base = root / directory
        if not base.is_dir():
            continue
        for path in sorted(p for p in base.rglob("*") if p.is_file()):
            rel = path.relative_to(root).as_posix()
            if SKIP_PARTS & set(path.relative_to(root).parts) or rel.endswith(".md"):
                continue
            if rel.startswith(SKIP_PREFIXES) or rel in SKIP_FILES or rel in HANDLED:
                continue
            try:
                lines = path.read_text(encoding="utf-8").splitlines()
            except UnicodeDecodeError:
                continue
            if rel.endswith(".py"):
                tree = ast.parse("\n".join(lines))
                docs = docstring_nodes(tree)
                for node in ast.walk(tree):
                    if isinstance(node, ast.Call) and PATTERN.search(call_name(node)):
                        fail(rel, node.lineno, "direct StartInstances call")
                    elif (
                        isinstance(node, ast.Constant)
                        and isinstance(node.value, str)
                        and id(node) not in docs
                        and PATTERN.search(node.value)
                    ):
                        fail(rel, node.lineno, "StartInstances string")
                continue
            for number in code_hits(lines, rel):
                fail(rel, number, "StartInstances outside the allowlist")


def main(argv):
    if len(argv) != 2:
        sys.exit("usage: start_paths_check.py <repo root>")
    root = Path(argv[1])
    for rel in HANDLED:
        if not (root / rel).is_file():
            fail(rel, 1, "file missing")
    if not findings:
        check_cli(root)
        check_start_py(root)
        check_ops_py(root)
        check_app_py(root)
        check_remote_start_tf(root)
        check_control_tf(root)
        check_wiring(root)
        scan_others(root)
    for finding in findings:
        print(finding)
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
