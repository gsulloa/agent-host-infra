"""Snapshot retention of the volume parking cycle (#63).

The only code in the repository that calls delete_snapshot. It runs inside the
daily (or manual) reconcile execution, with the lock taken, and deletes only
verified cycle snapshots that retention_core approved twice with fresh reads.
A failure here alerts; it never turns the data cycle into a failed one.
"""
import json
import os
import re

import awsio
import parking_core as core
import retention_core as rc
from awsio import ConditionFailed, call, get_item
from parking_core import LockLost, TransientAwsError
from retention_core import RetentionInvariantError

_KEYS = {"op", "cycle_id", "execution_id"}
_CYCLE_RE = re.compile(r"^[A-Za-z0-9_-]{1,32}$")
STATE_KEY = {"pk": "state", "sk": "current"}
_ID_CHUNK = 200
_MAX_MESSAGE = 280


class RetentionRejected(Exception):
    """Invalid input, invalid configuration or a lock this execution does not own."""


class RetentionIncomplete(Exception):
    """Retention finished what it could but something needs attention."""


def _log(**fields):
    print(json.dumps({"op": "retain", **fields}, default=str, sort_keys=True))


def _short(text):
    return str(text)[:_MAX_MESSAGE]


def _number(name, low, high):
    raw = os.environ.get(name, "")
    if not re.fullmatch(r"\d{1,4}", raw) or not low <= int(raw) <= high:
        raise RetentionRejected(_short(f"invalid_config: {name}"))
    return int(raw)


def _config():
    try:
        base = {"instance_id": awsio.env("INSTANCE_ID"), "project": awsio.env("PROJECT"),
                "kms_key_arn": awsio.env("KMS_KEY_ARN")}
    except core.ParkingError:
        raise RetentionRejected("invalid_config: environment") from None
    dry = os.environ.get("RETENTION_DRY_RUN", "")
    if dry not in ("0", "1"):
        raise RetentionRejected("invalid_config: RETENTION_DRY_RUN")
    return {**base, "keep_last": _number("KEEP_LAST", 1, 20), "keep_daily_days": _number("KEEP_DAILY_DAYS", 0, 35),
            "max_deletes": _number("MAX_DELETES", 1, 100), "dry_run": dry == "1"}


def _validate(event):
    if (not isinstance(event, dict) or set(event) != _KEYS or event["op"] != "retain"
            or not isinstance(event["cycle_id"], str) or not _CYCLE_RE.match(event["cycle_id"])
            or not isinstance(event["execution_id"], str) or not event["execution_id"].startswith("arn:")):
        raise RetentionRejected("invalid_input")


def _owned_lock(event):
    lock = get_item(awsio.LOCK_KEY)
    if (not lock or lock.get("owner") != event["execution_id"] or lock.get("cycle_id") != event["cycle_id"]
            or lock.get("action") != "reconcile"):
        raise RetentionRejected("lock_not_owned")
    return lock


def _verified_ids(state):
    out = set()
    for value in ((state or {}).get("last_verified_snapshots") or {}).values():
        sid = value.get("snapshot_id") if isinstance(value, dict) else value
        if isinstance(sid, str) and sid:
            out.add(sid)
    return out


def _plan(cfg, event):
    """A fresh decision: lock, state, snapshots and the volumes created from them."""
    lock = _owned_lock(event)
    state = get_item(STATE_KEY) or {}
    ec2 = awsio.ec2()
    snapshots = awsio.describe_all(ec2.describe_snapshots, "Snapshots", OwnerIds=["self"], Filters=[
        {"Name": f"tag:{core.TAG_PROJECT}", "Values": [cfg["project"]]},
        {"Name": f"tag:{core.TAG_MANAGED_BY}", "Values": [core.MANAGED_BY]},
        {"Name": f"tag:{core.TAG_PARKING}", "Values": [core.PARKING_VALUE]},
        {"Name": f"tag:{core.TAG_INSTANCE}", "Values": [cfg["instance_id"]]}])
    ids = sorted(s["SnapshotId"] for s in snapshots)
    protected_ids = _verified_ids(state)
    for start in range(0, len(ids), _ID_CHUNK):
        volumes = awsio.describe_all(ec2.describe_volumes, "Volumes", Filters=[
            {"Name": "snapshot-id", "Values": ids[start:start + _ID_CHUNK]}])
        protected_ids |= {v["SnapshotId"] for v in volumes if v.get("SnapshotId")}
    protected_cycles = {lock["cycle_id"]}
    if state.get("cycle_id") and state.get("phase") not in core.TERMINAL_PHASES:
        protected_cycles.add(state["cycle_id"])
    plan = rc.plan_retention(
        snapshots, instance_id=cfg["instance_id"], project=cfg["project"], kms_key_arn=cfg["kms_key_arn"],
        now=awsio.now(), keep_last=cfg["keep_last"], keep_daily_days=cfg["keep_daily_days"],
        protected_ids=protected_ids, protected_cycles=protected_cycles, max_deletes=cfg["max_deletes"])
    plan["starts"] = {s["SnapshotId"]: rc.start_time(s) for s in snapshots}
    return plan, lock


def _heartbeat(lock, execution_id):
    """Checks that this execution still owns the lock (a conditional rewrite of its own phase)."""
    try:
        call(awsio.table().update_item, Key=awsio.LOCK_KEY, UpdateExpression="SET #phase = :phase",
             ConditionExpression=core.COND_LOCK_OWNER,
             ExpressionAttributeNames={"#phase": "phase", "#owner": "owner"},
             ExpressionAttributeValues={":phase": lock["phase"], ":me": execution_id})
    except ConditionFailed:
        raise LockLost("lock_lost") from None


def _delete_expired_snapshot(role, sid, plan, cfg):
    """The one place that deletes a snapshot, after rereading and rechecking it."""
    ec2 = awsio.ec2()
    try:
        fresh = call(ec2.describe_snapshots, SnapshotIds=[sid], OwnerIds=["self"])["Snapshots"][0]
    except awsio.AwsCodeError as exc:
        if exc.aws_code == "InvalidSnapshot.NotFound":
            return "gone"
        raise
    if not rc.is_cycle_snapshot(fresh, role=role, instance_id=cfg["instance_id"], project=cfg["project"]):
        raise RetentionInvariantError(_short(f"{sid} is not a cycle snapshot of {role}"))
    if fresh.get("State") != "completed":
        raise RetentionInvariantError(_short(f"{sid} is not completed"))
    if not rc.is_verified(fresh):
        raise RetentionInvariantError(_short(f"{sid} is not verified"))
    if rc.is_held(fresh):
        raise RetentionInvariantError(_short(f"{sid} is held"))
    started = rc.start_time(fresh)
    newer = [k for k in plan["roles"][role]["keep"] if plan["starts"].get(k) and started
             and plan["starts"][k] > started]
    if not newer:
        raise RetentionInvariantError(_short(f"{sid} has no newer kept verified snapshot"))
    try:
        ec2.delete_snapshot(SnapshotId=sid)
    except Exception as exc:  # the snapshot may be alive: report it
        code = getattr(exc, "response", {}).get("Error", {}).get("Code", "Unknown")
        if code == "InvalidSnapshot.NotFound":
            return "gone"
        if code == "InvalidSnapshot.InUse":
            return "in_use"
        if code in core.TRANSIENT_CODES:
            raise TransientAwsError(code) from None
        return f"aws_error:{_short(code)}"
    return "deleted"


def _record(summary):
    """state.current.last_retention; no condition: it only describes the last run."""
    call(awsio.table().update_item, Key=STATE_KEY, UpdateExpression="SET #lr = :lr",
         ExpressionAttributeNames={"#lr": "last_retention"}, ExpressionAttributeValues={":lr": summary})


def _entry(plan, role, sid):
    return {"role": role, "snapshot_id": sid, "start_time": core.iso(plan["starts"][sid])}


def _preempt_requested():
    """A restore is waiting for the lock: retention can wait for the next run."""
    return bool((get_item(awsio.LOCK_KEY) or {}).get("preempt_requested"))


def _new_result(cfg):
    return {"schema": core.SCHEMA, "dry_run": cfg["dry_run"], "deleted": [], "would_delete": [], "deferred": 0,
            "kept": {}, "frozen": {}, "errors": []}


def _retain(event, cfg, result):
    first, lock = _plan(cfg, event)
    if cfg["dry_run"]:
        result["would_delete"] = [_entry(first, r, s) for r, s in first["deletes"]]
        final = first
    else:
        second, lock = _plan(cfg, event)
        planned = [item for item in first["deletes"] if item in second["deletes"]]
        final = second
        for done, (role, sid) in enumerate(planned):
            if _preempt_requested():
                _log(action="preempted", reasons=["restore_waiting"])
                result["deferred"] += len(planned) - done
                break
            try:
                _heartbeat(lock, event["execution_id"])
            except LockLost:
                result["errors"].append("lock_lost")
                break
            outcome = _delete_expired_snapshot(role, sid, second, cfg)
            _log(snapshot_id=sid, role=role, action=outcome if outcome in ("deleted", "gone") else "error",
                 reasons=[outcome])
            if outcome == "deleted":
                result["deleted"].append(_entry(second, role, sid))
            elif outcome != "gone":
                result["errors"].append(outcome)
    result["deferred"] += final["deferred"]
    result["kept"] = {role: len(entry["keep"]) for role, entry in final["roles"].items()}
    result["frozen"] = {role: entry["frozen"] for role, entry in final["roles"].items() if entry["frozen"]}
    for role, entry in final["roles"].items():
        for sid, reasons in entry["keep"].items():
            _log(snapshot_id=sid, role=role, action="kept", reasons=reasons)
        for sid, reason in entry["skip"].items():
            _log(snapshot_id=sid, role=role, action="skipped", reasons=[reason])
    return result


def _summary(result):
    return {"at": core.iso(awsio.now()), "dry_run": result["dry_run"],
            "deleted": [d["snapshot_id"] for d in result["deleted"]],
            "would_delete": [d["snapshot_id"] for d in result["would_delete"]],
            "kept": result["kept"], "deferred": result["deferred"], "frozen": result["frozen"],
            "errors": result["errors"]}


def handler(event, context=None):
    _validate(event)
    cfg = _config()
    result = _new_result(cfg)
    try:
        try:
            _retain(event, cfg, result)
        except Exception as exc:
            # Snapshots already deleted must show up in last_retention even if the run aborts.
            if result["deleted"]:
                result["errors"].append(_short(f"aborted:{exc.__class__.__name__}"))
                try:
                    _record(_summary(result))
                except Exception:  # the original failure is the one to report
                    pass
            raise
        _record(_summary(result))
    except awsio.AwsCodeError as exc:
        raise RetentionIncomplete(_short(f"aws_error:{exc.aws_code}")) from None
    if "lock_lost" in result["errors"]:
        raise LockLost("lock_lost")
    problems = list(result["errors"]) + [f"frozen:{code}" for code in result["frozen"].values()]
    if problems:
        raise RetentionIncomplete(_short("retention needs attention: " + ",".join(problems)))
    return result
