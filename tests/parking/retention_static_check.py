#!/usr/bin/env python3
"""Static proof that the only delete_snapshot sits behind every retention check.

Usage: retention_static_check.py DIR   (DIR holds the parking Lambda *.py files)
Exit 0 when the structure holds, 1 with one 'file:line: reason' per violation.

Required:
  * exactly one reference to .delete_snapshot in DIR, a call inside
    retention._delete_expired_snapshot;
  * before that call, inside the function, each check is an `if` that raises:
    is_cycle_snapshot, is_verified, is_held and "a newer kept snapshot exists";
  * _delete_expired_snapshot is called only by _retain, _retain only by
    handler, and before the call _retain plans twice (_plan) and renews the
    lock (_heartbeat);
  * retention_core.py does not import boto3 or botocore.
"""
import ast
import pathlib
import sys

TARGET = "_delete_expired_snapshot"
RUNNER = "_retain"
CHECKS = ("is_cycle_snapshot", "is_verified", "is_held")


def functions(tree):
    return [n for n in ast.walk(tree) if isinstance(n, ast.FunctionDef)]


def call_name(node):
    func = node.func
    if isinstance(func, ast.Name):
        return func.id
    if isinstance(func, ast.Attribute):
        return func.attr
    return None


def calls(tree, name):
    return [n for n in ast.walk(tree) if isinstance(n, ast.Call) and call_name(n) == name]


def raises(node):
    return any(isinstance(n, ast.Raise) for n in ast.walk(node))


def check(directory):
    errors = []
    trees = {}
    for path in sorted(pathlib.Path(directory).glob("*.py")):
        trees[path.name] = ast.parse(path.read_text(), filename=str(path))
    refs = [(name, node.lineno) for name, tree in trees.items() for node in ast.walk(tree)
            if isinstance(node, ast.Attribute) and node.attr == "delete_snapshot"]
    if len(refs) != 1 or refs[0][0] != "retention.py":
        errors.append(f"{directory}: expected exactly one delete_snapshot reference, in retention.py; found {refs}")
    retention = trees.get("retention.py")
    if retention is None:
        return errors + ["retention.py: missing"]
    func = next((f for f in functions(retention) if f.name == TARGET), None)
    if func is None:
        return errors + [f"retention.py: no {TARGET}"]
    inside = [c for c in calls(func, "delete_snapshot")]
    if len(inside) != 1:
        return errors + [f"retention.py:{func.lineno}: delete_snapshot must be called exactly once in {TARGET}"]
    line = inside[0].lineno
    guarded = [n for n in ast.walk(func) if isinstance(n, ast.If) and n.lineno < line and raises(n)]
    for check_name in CHECKS:
        if not any(check_name in ast.dump(n.test) for n in guarded):
            errors.append(f"retention.py:{line}: no 'if {check_name}(...) ... raise' before delete_snapshot")
    if not any("newer" in ast.dump(n.test) for n in guarded):
        errors.append(f"retention.py:{line}: no 'if not newer: raise' before delete_snapshot")
    for name, tree in trees.items():
        for fn in functions(tree):
            if calls(fn, TARGET) and not (name == "retention.py" and fn.name == RUNNER):
                errors.append(f"{name}:{fn.lineno}: only {RUNNER} may call {TARGET}")
            if calls(fn, RUNNER) and not (name == "retention.py" and fn.name == "handler"):
                errors.append(f"{name}:{fn.lineno}: only handler may call {RUNNER}")
    runner = next((f for f in functions(retention) if f.name == RUNNER), None)
    handler = next((f for f in functions(retention) if f.name == "handler"), None)
    if runner is None or not calls(runner, TARGET):
        errors.append(f"retention.py: {RUNNER} must call {TARGET}")
    else:
        call_line = min(c.lineno for c in calls(runner, TARGET))
        if len([c for c in calls(runner, "_plan") if c.lineno < call_line]) < 2:
            errors.append(f"retention.py:{call_line}: {RUNNER} must plan twice (_plan) before {TARGET}")
        if not [c for c in calls(runner, "_heartbeat") if c.lineno < call_line]:
            errors.append(f"retention.py:{call_line}: {RUNNER} must call _heartbeat before {TARGET}")
    if handler is None or not calls(handler, RUNNER):
        errors.append(f"retention.py: handler must call {RUNNER}")
    core = trees.get("retention_core.py")
    if core is not None:
        for node in ast.walk(core):
            names = [a.name for a in node.names] if isinstance(node, ast.Import) else \
                [node.module or ""] if isinstance(node, ast.ImportFrom) else []
            if any(n.split(".")[0] in ("boto3", "botocore") for n in names):
                errors.append(f"retention_core.py:{node.lineno}: must not import boto3 or botocore")
    return errors


def main(argv):
    if len(argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    errors = check(argv[1])
    for message in errors:
        print(f"retention-static-check: {message}", file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
