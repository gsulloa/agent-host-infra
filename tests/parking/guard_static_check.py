#!/usr/bin/env python3
"""Static proof that the only DeleteVolume sits behind every guard.

Usage: guard_static_check.py DIR   (DIR holds the parking Lambda *.py files)
Exit 0 when the structure holds, 1 with one message per violation otherwise.

Required, inside guard._delete_verified_volume and in this order:
  evaluate_guard(...) -> if <result>: raise GuardRejected
  -> update_item(ConditionExpression=...COND_LOCK_DELETE)
  -> evaluate_guard(...) again -> if <result>: raise GuardRejected
  -> the one *.delete_volume(...) call in the whole directory.
Nothing else may call delete_volume, nothing but retention.py may call delete_snapshot, and only handler may
call _delete_verified_volume.
"""
import ast
import pathlib
import sys

TARGET = "_delete_verified_volume"


def calls_named(tree, attr=None, name=None):
    for node in ast.walk(tree):
        if isinstance(node, ast.Call):
            func = node.func
            if attr and isinstance(func, ast.Attribute) and func.attr == attr:
                yield node
            if name and isinstance(func, ast.Name) and func.id == name:
                yield node


def raises_guard_rejected(node):
    return any(isinstance(n, ast.Raise) and n.exc is not None and "GuardRejected" in ast.dump(n.exc)
               for n in ast.walk(node))


def check(directory):
    errors = []
    files = sorted(pathlib.Path(directory).glob("*.py"))
    trees = {f.name: ast.parse(f.read_text(), filename=str(f)) for f in files}
    deletes = [(n, c.lineno) for n, t in trees.items() for c in calls_named(t, attr="delete_volume")]
    for name, tree in trees.items():
        if name == "retention.py":  # the one allowed caller; retention_static_check.py covers its detail
            continue
        for _ in calls_named(tree, attr="delete_snapshot"):
            errors.append(f"{name}: delete_snapshot is not allowed outside retention.py")
    if len(deletes) != 1:
        errors.append(f"expected exactly one delete_volume call, found {len(deletes)}: {deletes}")
    guard = trees.get("guard.py")
    func = next((n for n in ast.walk(guard) if isinstance(n, ast.FunctionDef) and n.name == TARGET), None) \
        if guard else None
    if func is None:
        return errors + [f"guard.py has no {TARGET}"]
    inside = [c.lineno for c in calls_named(func, attr="delete_volume")]
    if len(inside) != 1:
        return errors + [f"delete_volume must be called exactly once inside {TARGET}"]
    delete_line = inside[0]
    evals = sorted(c.lineno for c in calls_named(func, name="evaluate_guard") if c.lineno < delete_line) + \
        sorted(c.lineno for c in calls_named(func, attr="evaluate_guard") if c.lineno < delete_line)
    evals.sort()
    if len(evals) < 2:
        errors.append("evaluate_guard must run at least twice before delete_volume")
    results = {t.id for a in ast.walk(func) if isinstance(a, ast.Assign) and isinstance(a.value, ast.Call)
               and "evaluate_guard" in ast.dump(a.value.func) for t in a.targets if isinstance(t, ast.Name)}
    ifs = sorted(n.lineno for n in ast.walk(func) if isinstance(n, ast.If) and n.lineno < delete_line
                 and isinstance(n.test, ast.Name) and n.test.id in results and raises_guard_rejected(n))
    lock = sorted(c.lineno for c in ast.walk(func) if isinstance(c, ast.Call)
                  and c.lineno < delete_line and "COND_LOCK_DELETE" in ast.dump(c))
    if len(evals) >= 2:
        first, second = evals[0], evals[-1]
        if not any(first < i < second for i in ifs):
            errors.append("no 'if failures: raise GuardRejected' between the first and second evaluate_guard")
        if not any(i > second for i in ifs):
            errors.append("no 'if failures: raise GuardRejected' between the second evaluate_guard and delete_volume")
        if not lock:
            errors.append("the conditional lock update (COND_LOCK_DELETE) is missing before delete_volume")
        elif not any(first < l < second for l in lock):
            errors.append("the COND_LOCK_DELETE update must sit between the two evaluate_guard calls")
    if len(ifs) < 2:
        errors.append("fewer than two GuardRejected checks before delete_volume")
    for name, tree in trees.items():
        for fn in [n for n in ast.walk(tree) if isinstance(n, ast.FunctionDef)]:
            if fn.name in (TARGET, "handler" if name == "guard.py" else ""):
                continue
            if any(True for _ in calls_named(fn, name=TARGET)):
                errors.append(f"{name}:{fn.name} must not call {TARGET}")
    handler = next((n for n in ast.walk(guard) if isinstance(n, ast.FunctionDef) and n.name == "handler"), None)
    if handler is None or not any(True for _ in calls_named(handler, name=TARGET)):
        errors.append(f"handler must be the caller of {TARGET}")
    return errors


def main(argv):
    if len(argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    errors = check(argv[1])
    for message in errors:
        print(f"guard-static-check: {message}", file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
