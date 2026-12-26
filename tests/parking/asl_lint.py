#!/usr/bin/env python3
"""Structural linter for modules/parking/state_machine.asl.json.

Usage: asl_lint.py FILE   (exit 0 when clean; 1 with 'rule N: ...' lines)

The file is the Terraform template: ${var} placeholders are replaced with fake
values first. The rules keep the delete path out of the state machine and keep
every wait loop bounded by an ops poller.
"""
import json
import re
import sys

OPS_ARN = "arn:aws:lambda:us-east-1:123456789012:function:agent-host-parking-ops"
GUARD_ARN = "arn:aws:lambda:us-east-1:123456789012:function:agent-host-parking-guard"
RETENTION_ARN = "arn:aws:lambda:us-east-1:123456789012:function:agent-host-parking-retention"
DUMMY = {"ops_function_arn": OPS_ARN, "guard_function_arn": GUARD_ARN, "retention_function_arn": RETENTION_ARN,
         "alerts_topic_arn": "arn:aws:sns:us-east-1:123456789012:agent-host-alerts",
         "instance_id": "i-0123456789abcdef0"}
ALLOWED_RESOURCES = {
    OPS_ARN, GUARD_ARN, RETENTION_ARN, "arn:aws:states:::aws-sdk:ec2:detachVolume", "arn:aws:states:::aws-sdk:ec2:createSnapshot",
    "arn:aws:states:::aws-sdk:ec2:attachVolume", "arn:aws:states:::aws-sdk:ec2:startInstances",
    "arn:aws:states:::sns:publish",
}
FAILURE_CHAIN = {"Failure", "NotifyFailure", "NotifyFallback"}
# state -> where its Catch must go instead of Failure (the poll is the source of truth)
# The retention never fails the data cycle: it alerts and finishes (#63).
CATCH_EXCEPTIONS = {"ParkDetachRoot": "ParkInitRootLoop", "ParkDetachData": "ParkInitDataLoop", "NotifyInfo": "Done",
                    "Retain": "RetainAlert", "RetainAlert": "Finish"}
CONTINUES_ELSEWHERE = {"NotifyInfo", "Retain", "RetainAlert"}
FINISH_PREDECESSORS = {"RetainChoice", "Retain", "RetainAlert"}
RETENTION_NEVER_RETRIES = {"States.ALL", "States.TaskFailed", "RetentionInvariantError", "RetentionRejected"}
BOUNDING_OPS = {"acquire", "inspect"}


def render(text):
    def sub(match):
        name = match.group(1)
        if name not in DUMMY:
            raise KeyError(name)
        return DUMMY[name]
    return re.sub(r"\$\{(\w+)\}", sub, text)


def scopes(doc):
    """Yields (scope name, StartAt, states) for the root and every Map processor."""
    yield "root", doc.get("StartAt"), doc.get("States", {})
    for name, state in doc.get("States", {}).items():
        if state.get("Type") == "Map":
            proc = state.get("ItemProcessor", {})
            yield name, proc.get("StartAt"), proc.get("States", {})


def edges(state, with_catch=True):
    out = []
    if state.get("Next"):
        out.append(state["Next"])
    if state.get("Default"):
        out.append(state["Default"])
    out += [c["Next"] for c in state.get("Choices", []) if "Next" in c]
    if with_catch:
        out += [c["Next"] for c in state.get("Catch", [])]
    return out


def walk_values(node):
    if isinstance(node, dict):
        for key, value in node.items():
            yield key, value
            yield from walk_values(value)
    elif isinstance(node, list):
        for value in node:
            yield from walk_values(value)


def lint(text):
    errors = []
    if re.search(r"deletevolume", text, re.I):
        errors.append("rule 5: deleteVolume must not appear anywhere in the state machine")
    if re.search(r"deletesnapshot", text, re.I):
        errors.append("rule 5: deleteSnapshot must not appear anywhere in the state machine")
    try:
        doc = json.loads(render(text))
    except KeyError as exc:
        return errors + [f"rule 1: unknown template variable {exc}"]
    except ValueError as exc:
        return errors + [f"rule 1: invalid JSON: {exc}"]
    if "QueryLanguage" in text and "JSONata" in text:
        errors.append("rule 6: JSONata is not allowed")
    for key, value in walk_values(doc):
        if key.endswith(".$") and isinstance(value, str) and value.startswith("States."):
            errors.append(f"rule 6: intrinsic function in {key}")
    top = doc.get("States", {})
    all_states = []
    for scope, start, states in scopes(doc):
        if start not in states:
            errors.append(f"rule 2: {scope} StartAt {start!r} is not a state")
        for name, state in states.items():
            all_states.append((scope, name, state))
            for target in edges(state):
                if target not in states:
                    errors.append(f"rule 2: {scope}.{name} points to missing state {target!r}")
            if state.get("Type") == "Parallel":
                errors.append(f"rule 6: Parallel state {name}")
            if state.get("Type") not in ("Succeed", "Fail", "Choice") and not state.get("Next") \
                    and not state.get("End"):
                errors.append(f"rule 3: {scope}.{name} is not terminal and has no Next")
        reached, todo = set(), [start]
        while todo:
            current = todo.pop()
            if current in reached or current not in states:
                continue
            reached.add(current)
            todo += edges(states[current])
        for name in set(states) - reached:
            errors.append(f"rule 3: {scope}.{name} is unreachable")
    for scope, name, state in all_states:
        if state.get("Type") == "Task":
            if state.get("Resource") not in ALLOWED_RESOURCES:
                errors.append(f"rule 4: {name} uses a resource outside the allowlist: {state.get('Resource')}")
            if "TimeoutSeconds" not in state:
                errors.append(f"rule 7: task {name} has no TimeoutSeconds")
    for name, state in top.items():
        if state.get("Type") not in ("Task", "Map") or name in FAILURE_CHAIN:
            continue
        catches = [c for c in state.get("Catch", []) if "States.ALL" in c["ErrorEquals"]]
        want = CATCH_EXCEPTIONS.get(name, "Failure")
        if not any(c["Next"] == want for c in catches):
            errors.append(f"rule 7: {name} must catch States.ALL and go to {want}")
        if name in CATCH_EXCEPTIONS and name not in CONTINUES_ELSEWHERE and state.get("Next") != want:
            errors.append(f"rule 7: {name} must continue to the poll Init {want}")
    for scope, name, state in all_states:
        if name == "GuardOne":
            for retry in state.get("Retry", []):
                bad = {"States.ALL", "States.TaskFailed", "GuardRejected"} & set(retry["ErrorEquals"])
                if bad:
                    errors.append(f"rule 8: GuardOne must not retry {sorted(bad)}")
    preds = [(n, c) for n, s in top.items() for c in s.get("Choices", []) if c.get("Next") == "ParkGuard"]
    others = [n for n, s in top.items() if n != "ParkSnapReady" and "ParkGuard" in edges(s)]
    if others or len(preds) != 1 or preds[0][0] != "ParkSnapReady" or preds[0][1].get("BooleanEquals") is not True \
            or preds[0][1].get("Variable") != "$.loop.done" or any(
            "ParkGuard" in (s.get("Catch") and [c["Next"] for c in s["Catch"]] or []) for s in top.values()) \
            or doc.get("StartAt") == "ParkGuard":
        errors.append("rule 9: ParkGuard must be reached only from ParkSnapReady when $.loop.done is true")
    guard_states = [(s, n) for s, n, st in all_states if st.get("Resource") == GUARD_ARN]
    if guard_states != [("ParkGuard", "GuardOne")]:
        errors.append(f"rule 10: the guard Lambda may only be GuardOne inside ParkGuard, found {guard_states}")
    ops_by_state = {n: (st.get("Parameters") or {}).get("op", "") for n, st in top.items() if st.get("Type") == "Task"}
    for name, state in top.items():
        if state.get("Type") != "Wait":
            continue
        def descend(start):
            seen, todo = set(), [start]
            while todo:
                cur = todo.pop()
                for nxt in edges(top[cur], with_catch=False) if cur in top else []:
                    if nxt not in seen:
                        seen.add(nxt)
                        todo.append(nxt)
            return seen
        forward = descend(name)
        if name not in forward:
            continue
        cycle = {s for s in forward if name in descend(s)} | {name}
        if not any(ops_by_state.get(s, "").startswith("poll_") or ops_by_state.get(s) in BOUNDING_OPS for s in cycle):
            errors.append(f"rule 11: the wait loop through {name} has no bounding ops poller")
    for name, state in top.items():
        if name != "Failed" and "Failed" in edges(state) and name not in FAILURE_CHAIN:
            errors.append(f"rule 12: {name} must not reach Failed")
    errors += retention_rules(top, all_states)
    return errors


def retention_rules(top, all_states):
    """Rules 13-15: the retention runs only from the reconcile branch and never fails the cycle."""
    errors = []
    holders = [(scope, name) for scope, name, st in all_states if st.get("Resource") == RETENTION_ARN]
    if holders != [("root", "Retain")]:
        errors.append(f"rule 13: the retention Lambda may only be the Retain state, found {holders}")
    retain = top.get("Retain")
    if retain is not None:
        preds = [n for n, st in top.items() if "Retain" in edges(st)]
        choice = top.get("RetainChoice") or {}
        rules = [c for c in choice.get("Choices", []) if c.get("Next") == "Retain"]
        if preds != ["RetainChoice"] or choice.get("Default") == "Retain" or len(rules) != 1 \
                or rules[0].get("Variable") != "$.lock.action" or rules[0].get("StringEquals") != "reconcile":
            errors.append("rule 13: Retain must be reached only from RetainChoice when $.lock.action is reconcile")
        if any(c.get("Next") in FAILURE_CHAIN or c.get("Next") == "Failed" for c in retain.get("Catch", [])):
            errors.append("rule 13: a retention failure must not go to the failure chain")
        for retry in retain.get("Retry", []):
            bad = RETENTION_NEVER_RETRIES & set(retry["ErrorEquals"])
            if bad:
                errors.append(f"rule 15: Retain must not retry {sorted(bad)}")
    finish_preds = {n for n, st in top.items() if "Finish" in edges(st)}
    if finish_preds != FINISH_PREDECESSORS:
        errors.append(f"rule 14: Finish must be reached only from {sorted(FINISH_PREDECESSORS)}, found {sorted(finish_preds)}")
    return errors


def main(argv):
    if len(argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    with open(argv[1]) as handle:
        errors = lint(handle.read())
    for message in errors:
        print(message, file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
