#!/usr/bin/env python3
"""Coherence between the volume parking code and its runbook (#63).

Usage: parking_docs_check.py <repo-root>

Checks that docs/operations.md documents every error code of
lambda/parking/parking_core.py and lambda/control/parking.py (one table row each
in "Volume parking error codes"), every DataState phase (in "Phases"), has the
runbook sections, and that docs/deployment.md mentions every volume_parking_*
variable of envs/prod/variables.tf. Prints "<file>: <reason>" per problem;
exit status 0 clean, 1 findings, 2 usage error.
"""
import ast
import os
import re
import sys

REQUIRED_HEADINGS = (
    "## Volume parking (#58)",
    "### Phases",
    "### Volume parking error codes",
    "### Snapshot retention",
    "### Recover manually from a snapshot (human)",
    "### Kill switch: pause parking and go back to live volumes (human)",
    "### Check for orphaned volumes and hidden costs",
    "### DLM and pre-parking snapshots",
)


def read(root, rel):
    with open(os.path.join(root, rel), encoding="utf-8") as handle:
        return handle.read()


def string_tuple(root, rel, name):
    """The string constants assigned to NAME at the top level of a Python file."""
    tree = ast.parse(read(root, rel), filename=rel)
    for node in tree.body:
        if isinstance(node, ast.Assign) and any(isinstance(t, ast.Name) and t.id == name for t in node.targets):
            return [n.value for n in ast.walk(node.value) if isinstance(n, ast.Constant) and isinstance(n.value, str)]
    return []


def section(text, heading):
    """Lines under the heading up to the next heading of the same or a higher level."""
    level = len(heading) - len(heading.lstrip("#"))
    out, inside = [], False
    for line in text.splitlines():
        if line.rstrip() == heading:
            inside = True
            continue
        match = re.match(r"^(#{1,6}) ", line)
        if inside and match and len(match.group(1)) <= level:
            break
        if inside:
            out.append(line)
    return out


def first_cell_tokens(lines):
    tokens = set()
    for line in lines:
        if line.startswith("|"):
            cells = line.split("|")
            if len(cells) > 2:
                tokens.update(re.findall(r"`([^`]+)`", cells[1]))
    return tokens


def check(root):
    errors = []
    ops_rel, dep_rel = "docs/operations.md", "docs/deployment.md"
    ops = read(root, ops_rel)
    lines = ops.splitlines()
    for heading in REQUIRED_HEADINGS:
        if heading not in lines:
            errors.append(f"{ops_rel}: missing heading {heading!r}")
    codes = set(string_tuple(root, "lambda/parking/parking_core.py", "ERROR_CODES"))
    control = os.path.join(root, "lambda/control/parking.py")
    if os.path.exists(control):
        codes |= set(string_tuple(root, "lambda/control/parking.py", "ERROR_CODES"))
    if not codes:
        errors.append("lambda/parking/parking_core.py: no ERROR_CODES found")
    documented = first_cell_tokens(section(ops, "### Volume parking error codes"))
    for code in sorted(codes - documented):
        errors.append(f"{ops_rel}: error code {code!r} has no row in 'Volume parking error codes'")
    phases = set(string_tuple(root, "lambda/parking/parking_core.py", "PHASES"))
    in_table = first_cell_tokens(section(ops, "### Phases"))
    for phase in sorted(phases - in_table):
        errors.append(f"{ops_rel}: phase {phase!r} has no row in 'Phases'")
    deployment = read(root, dep_rel)
    variables = re.findall(r'^variable "(volume_parking_[a-z_]+)"', read(root, "envs/prod/variables.tf"), re.M)
    if not variables:
        errors.append("envs/prod/variables.tf: no volume_parking_* variables found")
    for name in variables:
        if name not in deployment:
            errors.append(f"{dep_rel}: variable {name} is not documented")
    return errors


def main(argv):
    if len(argv) != 2 or not os.path.isdir(argv[1]):
        print(__doc__, file=sys.stderr)
        return 2
    try:
        errors = check(argv[1])
    except (OSError, SyntaxError) as exc:
        print(f"parking-docs-check: {type(exc).__name__}: {exc}", file=sys.stderr)
        return 2
    for message in errors:
        print(message)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
