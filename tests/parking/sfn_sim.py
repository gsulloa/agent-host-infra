"""Interpreter for the subset of Amazon States Language the parking state machine uses.

Runs modules/parking/state_machine.asl.json step by step against a FakeWorld,
calling the real ops/guard handlers, so tests can interleave executions, inject
faults and check the no-data-loss invariants after every step.
"""
import copy
import json
import pathlib
import re
from datetime import timedelta

from tests.parking.fakeaws import ClientError, FakeWorld  # noqa: F401  (installs the fake boto3)
from tests.parking import asl_lint
import guard
import ops
import parking_core as core
import retention
import retention_core

ASL = pathlib.Path(__file__).resolve().parents[2] / "modules" / "parking" / "state_machine.asl.json"
ARN_PREFIX = "arn:aws:states:us-east-1:123456789012:execution:agent-host-parking:"
RUNTIME = "States.Runtime"


class SfnError(Exception):
    def __init__(self, error, cause=""):
        self.error, self.cause = error, cause
        super().__init__(f"{error}: {cause}")


def snake(name):
    return re.sub(r"(?<!^)([A-Z])", r"_\1", name).lower()


def jpath(expr, data, ctx):
    if expr == "$":
        return data
    if expr.startswith("$$."):
        cur, rest = ctx, expr[3:]
    elif expr.startswith("$."):
        cur, rest = data, expr[2:]
    else:
        raise SfnError(RUNTIME, f"unsupported path {expr}")
    for part in rest.split("."):
        match = re.fullmatch(r"(\w+)((?:\[\d+\])*)", part)
        if not match:
            raise SfnError(RUNTIME, f"unsupported path {expr}")
        try:
            cur = cur[match.group(1)]
            for index in re.findall(r"\[(\d+)\]", match.group(2)):
                cur = cur[int(index)]
        except (KeyError, IndexError, TypeError):
            raise SfnError(RUNTIME, f"path {expr} not found") from None
    return cur


def resolve(node, data, ctx):
    if isinstance(node, dict):
        out = {}
        for key, value in node.items():
            if key.endswith(".$"):
                out[key[:-2]] = copy.deepcopy(jpath(value, data, ctx))
            else:
                out[key] = resolve(value, data, ctx)
        return out
    if isinstance(node, list):
        return [resolve(v, data, ctx) for v in node]
    return node


def put_path(data, result, path):
    if path is None:
        return copy.deepcopy(data)
    if path == "$":
        return copy.deepcopy(result)
    out = copy.deepcopy(data) if isinstance(data, dict) else {}
    cur = out
    parts = path[2:].split(".")
    for part in parts[:-1]:
        cur = cur.setdefault(part, {})
    cur[parts[-1]] = copy.deepcopy(result)
    return out


def matches(error, equals):
    for item in equals:
        if error == RUNTIME:
            return False
        if item == "States.ALL" or item == error:
            return True
        if item == "States.TaskFailed" and error != "States.Timeout":
            return True
    return False


def eval_rule(rule, data, ctx):
    if "And" in rule:
        return all(eval_rule(r, data, ctx) for r in rule["And"])
    if "Or" in rule:
        return any(eval_rule(r, data, ctx) for r in rule["Or"])
    if "Not" in rule:
        return not eval_rule(rule["Not"], data, ctx)
    if "IsPresent" in rule:
        try:
            jpath(rule["Variable"], data, ctx)
            present = True
        except SfnError:
            present = False
        return present == rule["IsPresent"]
    value = jpath(rule["Variable"], data, ctx)
    if "BooleanEquals" in rule:
        return isinstance(value, bool) and value == rule["BooleanEquals"]
    if "StringEquals" in rule:
        return value == rule["StringEquals"]
    raise SfnError(RUNTIME, "unsupported comparison")


class Frame:
    def __init__(self, states, name, data, item_of=None):
        self.states, self.name, self.data, self.item_of = states, name, data, item_of
        self.entry = data
        self.map = None


class Execution:
    def __init__(self, sim, name, request, order):
        self.sim, self.name, self.request, self.order = sim, name, request, order
        self.id = ARN_PREFIX + name
        self.started = sim.world.clock
        self.stack = [Frame(sim.doc["States"], sim.doc["StartAt"], copy.deepcopy(request))]
        self.status, self.output, self.error = "RUNNING", None, None
        self.wake_at, self.steps, self.retries = self.started, 0, {}
        sim.world.executions[self.id] = "RUNNING"
        self.trace = []

    @property
    def current(self):
        return self.stack[-1].name

    def ctx(self):
        return {"Execution": {"Id": self.id, "Name": self.name, "Input": self.request,
                              "StartTime": self.started.strftime("%Y-%m-%dT%H:%M:%S.000Z")}}

    def finish(self, status, output=None, error=None):
        self.status, self.output, self.error = status, output, error
        self.sim.world.executions[self.id] = status

    # --- one state ----------------------------------------------------------
    def step(self):
        world = self.sim.world
        world.current_execution = self.id
        self.steps += 1
        frame = self.stack[-1]
        state = frame.states[frame.name]
        self.trace.append(frame.name)
        try:
            self._run(frame, state)
        except SfnError as exc:
            self._error(frame, state, exc)
        finally:
            world.current_execution = None

    def _run(self, frame, state):
        kind, data, ctx = state["Type"], frame.data, self.ctx()
        if kind == "Pass":
            out = copy.deepcopy(state["Result"]) if "Result" in state else (
                resolve(state["Parameters"], data, ctx) if "Parameters" in state else data)
            self._advance(frame, state, put_path(data, out, state.get("ResultPath", "$")))
        elif kind == "Wait":
            self.wake_at = self.sim.world.clock + timedelta(seconds=state["Seconds"])
            self._advance(frame, state, data)
        elif kind == "Choice":
            for rule in state.get("Choices", []):
                if eval_rule(rule, data, ctx):
                    return self._goto(frame, rule["Next"], data)
            if "Default" not in state:
                raise SfnError("States.NoChoiceMatched", frame.name)
            self._goto(frame, state["Default"], data)
        elif kind == "Succeed":
            self._leave(frame, state, data)
        elif kind == "Fail":
            self.finish("FAILED", error={"Error": state["Error"], "Cause": state.get("Cause", "")})
        elif kind == "Task":
            params = resolve(state.get("Parameters", {}), data, ctx)
            try:
                result = self._invoke(state, params)
            finally:
                self.sim.world.advance(1)
            if "ResultSelector" in state:
                result = resolve(state["ResultSelector"], result, ctx)
            out = put_path(data, result, state.get("ResultPath", "$"))
            self._advance(frame, state, out)
        elif kind == "Map":
            frame.map = {"items": copy.deepcopy(jpath(state["ItemsPath"], data, ctx)), "idx": 0, "results": []}
            self._next_item(frame, state)
        else:
            raise SfnError(RUNTIME, f"unsupported state type {kind}")

    def _goto(self, frame, name, data):
        frame.name, frame.data, frame.entry = name, data, data
        self.retries = {}

    def _leave(self, frame, state, data):
        if "OutputPath" in state:
            data = jpath(state["OutputPath"], data, self.ctx())
        if frame.item_of is None:
            self.finish("SUCCEEDED", output=data)
        else:
            self._item_done(data)

    def _advance(self, frame, state, out):
        if "OutputPath" in state:
            out = jpath(state["OutputPath"], out, self.ctx())
        if state.get("End"):
            if frame.item_of is None:
                return self.finish("SUCCEEDED", output=out)
            return self._item_done(out)
        self._goto(frame, state["Next"], out)

    # --- Map ----------------------------------------------------------------
    def _next_item(self, parent, state):
        info = parent.map
        if info["idx"] >= len(info["items"]):
            result = put_path(parent.entry, info["results"], state.get("ResultPath", "$"))
            parent.map = None
            return self._advance(parent, state, result)
        proc = state["ItemProcessor"]
        item = info["items"][info["idx"]]
        self.stack.append(Frame(proc["States"], proc["StartAt"], item, item_of=parent))

    def _item_done(self, out):
        frame = self.stack.pop()
        parent = frame.item_of
        parent.map["results"].append(out)
        parent.map["idx"] += 1
        self._next_item(parent, parent.states[parent.name])

    # --- errors ----------------------------------------------------------------
    def _error(self, frame, state, exc):
        error = exc.error
        if error != RUNTIME:
            for i, retrier in enumerate(state.get("Retry", [])):
                if not matches(error, retrier["ErrorEquals"]):
                    continue
                key = (id(frame), frame.name, i)
                used = self.retries.get(key, 0)
                if used < retrier.get("MaxAttempts", 3):
                    self.retries[key] = used + 1
                    delay = retrier.get("IntervalSeconds", 1) * retrier.get("BackoffRate", 2.0) ** used
                    self.wake_at = self.sim.world.clock + timedelta(seconds=delay)
                    if frame.map is not None:
                        frame.map = None
                        self.stack = self.stack[:self.stack.index(frame) + 1]
                    return
                break
            for catcher in state.get("Catch", []):
                if matches(error, catcher["ErrorEquals"]):
                    out = put_path(frame.entry, {"Error": error, "Cause": exc.cause}, catcher.get("ResultPath", "$"))
                    if frame.map is not None:
                        frame.map = None
                    return self._goto(frame, catcher["Next"], out)
        if frame.item_of is not None:
            self.stack.pop()
            parent = frame.item_of
            return self._error(parent, parent.states[parent.name], exc)
        self.finish("FAILED", error={"Error": error, "Cause": exc.cause})

    # --- task backends -------------------------------------------------------------
    def _invoke(self, state, params):
        resource, world = state["Resource"], self.sim.world
        lambdas = {self.sim.ops_arn: ("ops", ops.handler), self.sim.guard_arn: ("guard", guard.handler),
                   self.sim.retention_arn: ("retention", retention.handler)}
        if resource in lambdas:
            label, handler = lambdas[resource]
            world.current_lambda = label
            try:
                result = handler(json.loads(json.dumps(params)))
            except (core.ParkingError, core.GuardRejected, core.TransientAwsError, core.LockLost,
                    retention.RetentionRejected, retention.RetentionIncomplete,
                    retention_core.RetentionInvariantError) as exc:
                name = type(exc).__name__
                raise SfnError(name, json.dumps({"errorMessage": str(exc), "errorType": name})) from None
            finally:
                world.current_lambda = None
            return json.loads(json.dumps(result, default=str))
        if resource.startswith("arn:aws:states:::aws-sdk:ec2:"):
            method = snake(resource.rsplit(":", 1)[1])
            try:
                return getattr(world.client("ec2"), method)(**copy.deepcopy(params))
            except ClientError as exc:
                raise SfnError("Ec2.Ec2Exception", str(exc)) from None
        if resource == "arn:aws:states:::sns:publish":
            try:
                world._call("sns", "publish", params)
            except ClientError as exc:
                raise SfnError("Sns.SnsException", str(exc)) from None
            if len(params.get("Subject", "")) > 100:
                raise SfnError("Sns.InvalidParameterException", "Subject too long")
            world.sns.append({"exec": self.id, **params})
            return {"MessageId": f"msg-{len(world.sns)}"}
        raise AssertionError(f"unexpected resource {resource}")


class Sim:
    def __init__(self, world, asl_path=ASL):
        self.world = world
        text = asl_lint.render(pathlib.Path(asl_path).read_text())
        self.doc = json.loads(text)
        self.ops_arn, self.guard_arn = asl_lint.OPS_ARN, asl_lint.GUARD_ARN
        self.retention_arn = asl_lint.RETENTION_ARN
        self.executions = []
        self.checked = 0

    def start(self, name, request):
        execution = Execution(self, name, request, len(self.executions))
        self.executions.append(execution)
        return execution

    def step(self, execution):
        if execution.wake_at > self.world.clock:
            self.world.advance((execution.wake_at - self.world.clock).total_seconds())
        execution.step()
        self.world.check_invariants()

    def run(self, executions=None, *, until=None, max_steps=20000):
        """Runs the executions, always stepping the one that wakes first."""
        executions = executions or self.executions
        for _ in range(max_steps):
            live = [e for e in executions if e.status == "RUNNING"]
            if not live or (until is not None and until()):
                return
            self.step(min(live, key=lambda e: (e.wake_at, e.steps, e.order)))
        raise AssertionError("simulation did not finish: " + ",".join(e.current for e in executions))

    def run_alone(self, execution, steps):
        for _ in range(steps):
            if execution.status != "RUNNING":
                break
            self.step(execution)

    def violations(self):
        out = list(self.world.violations)
        for execution in self.executions:
            retention_alerts = [m for m in self.world.sns if m["exec"] == execution.id and "retention" in m["Subject"]]
            if execution.status == "FAILED":
                alerts = [m for m in self.world.sns if m["exec"] == execution.id and m not in retention_alerts]
                if len(alerts) != 1:
                    out.append(f"I5: failed execution {execution.name} published {len(alerts)} alerts")
            if "RetainAlert" in execution.trace:
                # A retention failure alerts once and never fails the cycle by itself; a later,
                # unrelated failure (for example DynamoDB down for Finish) fails it on its own account.
                after = execution.trace[execution.trace.index("RetainAlert"):]
                if len(retention_alerts) != 1 or (execution.status != "SUCCEEDED" and "Failure" not in after):
                    out.append(f"I10: retention failure in {execution.name} gave {len(retention_alerts)} "
                               f"retention alerts and ended {execution.status}")
        return out
