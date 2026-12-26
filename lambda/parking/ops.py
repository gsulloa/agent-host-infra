"""Decisions, waiters, state and lock of the volume parking Step Function.

Every op is a small step of the state machine. Ops never delete volumes or
snapshots; the only code that may delete a volume is guard.py.
"""
import json
import os

import awsio
import parking_core as core
from awsio import ConditionFailed, call, get_item, plain
from parking_core import LockLost, ParkingError

ALL_NAMES = {"#owner": "owner", "#phase": "phase", "#preempt": "preempt_requested"}
TTL_CYCLE_S = 30 * 86400
TTL_HISTORY_S = 180 * 86400


def _log(op, **fields):
    print(json.dumps({"op": op, **fields}, default=str, sort_keys=True))


def _iso():
    return core.iso(awsio.now())


def _epoch():
    return int(awsio.now().timestamp())


# --- DynamoDB helpers ---------------------------------------------------------
def _update(key, attrs, *, cond=None, values=None, return_new=False):
    """UpdateItem SET of plain attributes with an optional exact condition."""
    names, vals, sets = {}, dict(values or {}), []
    for i, (attr, value) in enumerate(attrs.items()):
        names[f"#s{i}"] = attr
        vals[f":s{i}"] = value
        sets.append(f"#s{i} = :s{i}")
    expression = "SET " + ", ".join(sets)
    used = (cond or "") + expression
    names.update({k: v for k, v in ALL_NAMES.items() if k in (cond or "")})
    kwargs = {"Key": key, "UpdateExpression": expression, "ExpressionAttributeNames": names,
              "ExpressionAttributeValues": {k: v for k, v in vals.items() if k in used}}
    if cond:
        kwargs["ConditionExpression"] = cond
    if return_new:
        kwargs["ReturnValues"] = "ALL_NEW"
    result = call(awsio.table().update_item, **kwargs)
    return plain(result.get("Attributes", {})) if return_new else None


def _cycle_key(cycle_id):
    return {"pk": f"cycle#{cycle_id}", "sk": "meta"}


STATE_KEY = {"pk": "state", "sk": "current"}


def _cycle(cycle_id):
    item = get_item(_cycle_key(cycle_id))
    if item is None:
        raise ParkingError("internal", "cycle not found")
    return item


def _release(execution_id):
    try:
        call(awsio.table().delete_item, Key=awsio.LOCK_KEY, ConditionExpression=core.COND_LOCK_OWNER,
             ExpressionAttributeNames={"#owner": "owner"}, ExpressionAttributeValues={":me": execution_id})
    except ConditionFailed:
        _log("release", released=False, reason="not_owner")


def _touch(execution_id, phase, *, verifying=False):
    """Writes the lock phase iff this execution still owns it; returns the lock."""
    cond = core.COND_LOCK_VERIFYING if verifying else core.COND_LOCK_OWNER
    values = {":me": execution_id}
    if verifying:
        values[":false"] = False
    try:
        return _update(awsio.LOCK_KEY, {"phase": phase}, cond=cond, values=values, return_new=True)
    except ConditionFailed:
        lock = get_item(awsio.LOCK_KEY)
        if verifying and lock and lock.get("owner") == execution_id:
            return {**lock, "preempt_requested": True}
        raise LockLost(f"lock is not owned by {execution_id}") from None


# --- DataState ---------------------------------------------------------------
def _write_data_state(cycle_id, phase, progress, since, *, at=None, err=None):
    value = core.format_data_state(phase=phase, progress=progress, since=since, updated=_iso(),
                                   cycle=cycle_id, at=at, err=err)
    call(awsio.ec2().create_tags, Resources=[awsio.env("INSTANCE_ID")],
         Tags=[{"Key": core.DATA_STATE_TAG, "Value": value}])


def _enter_phase(cycle, execution_id, phase, progress=0, *, verifying=False):
    """Moves lock and DataState to a phase; returns the lock item."""
    lock = _touch(execution_id, phase, verifying=verifying)
    if lock.get("preempt_requested") and verifying:
        return lock
    log = cycle.setdefault("phase_log", [])
    now = _iso()
    changed = not log or log[-1]["phase"] != phase
    if changed:
        log.append({"phase": phase, "at": now})
        cycle["progress"] = progress
        _update(_cycle_key(cycle["cycle_id"]), {"phase_log": log, "progress": progress})
        _write_data_state(cycle["cycle_id"], phase, progress, now)
        _update(STATE_KEY, {"phase": phase, "progress": progress, "phase_started_at": now, "updated_at": now,
                            "cycle_id": cycle["cycle_id"], "action": cycle["action"]})
    elif progress != cycle.get("progress"):
        cycle["progress"] = progress
        _update(_cycle_key(cycle["cycle_id"]), {"progress": progress})
        _write_data_state(cycle["cycle_id"], phase, progress, log[-1]["at"])
        _update(STATE_KEY, {"progress": progress, "updated_at": now})
    return lock


# --- request / output ----------------------------------------------------------
def _default_rate():
    return int(os.environ.get("DEFAULT_INIT_RATE", "0") or 0)


def _output(cycle_id, action, outcome, *, cycle=None, durations=None, owner_execution=None):
    cycle = cycle or {}
    plan = cycle.get("plan") or {}
    created = cycle.get("created") or {}
    volumes = {}
    for role in core.ROLES:
        entry = plan.get(role)
        if entry:
            volumes[role] = {"volume_id": created.get(role) or entry.get("volume_id"),
                             "source": entry.get("source"), "snapshot_id": entry.get("snapshot_id"),
                             "size_gb": entry.get("size_gb", entry.get("size"))}
    out = {"schema": core.SCHEMA, "action": action, "outcome": outcome, "cycle_id": cycle_id,
           "instance_id": awsio.env("INSTANCE_ID"), "volumes": volumes,
           "phase_durations_s": durations or {}, "volume_initialization_rate_mibps": cycle.get("rate", 0)}
    if owner_execution:
        out["owner_execution"] = owner_execution
    return out


def _skip(cycle_id, action, outcome, attempt, **extra):
    return {"acquired": False, "wait": False, "attempt": attempt, "cycle_id": cycle_id, "action": action,
            "result": _output(cycle_id, action, outcome, **extra)}


def _initial_phase(request):
    if request["action"] == "restore":
        return "restore:waiting"
    if request["action"] == "reconcile":
        return "reconcile:inspecting"
    return "seed:snapshotting" if request["mode"] == "seed" else "park:detaching"


def _owner_status(owner):
    try:
        return call(awsio.sfn().describe_execution, executionArn=owner)["status"]
    except awsio.AwsCodeError as exc:
        if exc.aws_code == "ExecutionDoesNotExist":
            return None
        raise


def _create_cycle(cycle_id, request, execution_id, taken_over):
    item = {"pk": f"cycle#{cycle_id}", "sk": "meta", "cycle_id": cycle_id, "action": request["action"],
            "mode": request["mode"], "execution_id": execution_id, "stop_ref": None, "plan": None,
            "snapshots": [], "deleting": {}, "created": {}, "phase_log": [], "progress": 0,
            "wait_stopped_attempts": 0, "rate": request["rate"], "start": request["start"],
            "taken_over": taken_over, "started_at": _iso(), "expires_at": _epoch() + TTL_CYCLE_S}
    call(awsio.table().put_item, Item=item)


def _acquire(event):
    request = core.validate_request(event.get("request"), _default_rate())
    action, execution_id = request["action"], event["execution_id"]
    cycle_id = core.make_cycle_id(core.cycle_kind(request), execution_id, event["execution_start"])
    attempt = int(event.get("attempt", 0))
    if action in ("park", "reconcile"):
        value = call(awsio.ssm().get_parameter, Name=awsio.env("ENABLED_PARAM"))["Parameter"]["Value"]
        if value != "enabled":
            return _skip(cycle_id, action, "disabled", attempt)
    now = _iso()
    mine = {"pk": "lock", "sk": "lock", "owner": execution_id, "action": action, "mode": request["mode"],
            "cycle_id": cycle_id, "phase": _initial_phase(request), "preempt_requested": False, "acquired_at": now}
    taken_over = False
    for _ in range(3):
        try:
            call(awsio.table().put_item, Item=mine, ConditionExpression=core.COND_LOCK_FREE)
            break
        except ConditionFailed:
            lock = get_item(awsio.LOCK_KEY)
            if lock is None:
                continue
            decision = core.decide_lock(action, execution_id, lock, _owner_status(lock["owner"]))
            kind = decision["decision"]
            if kind == "acquire":
                break
            if kind == "skip":
                return _skip(cycle_id, action, decision["reason"], attempt,
                             owner_execution=lock["owner"] if decision["reason"] == "already_in_progress" else None)
            if kind == "takeover":
                try:
                    _update(awsio.LOCK_KEY, {k: v for k, v in mine.items() if k not in ("pk", "sk")},
                            cond=core.COND_LOCK_TAKEOVER, values={":old": lock["owner"]})
                except ConditionFailed:
                    return _wait(cycle_id, action, attempt, request)
                taken_over = True
                break
            if decision["preempt"]:
                try:
                    _update(awsio.LOCK_KEY, {"preempt_requested": True}, cond=core.COND_LOCK_PREEMPT,
                            values={":old": lock["owner"], ":deleting": core.PHASE_VERIFYING})
                except ConditionFailed:
                    pass
            return _wait(cycle_id, action, attempt, request)
    else:
        return _wait(cycle_id, action, attempt, request)
    _create_cycle(cycle_id, request, execution_id, taken_over)
    _log("acquire", action=action, cycle_id=cycle_id, taken_over=taken_over)
    return {"acquired": True, "wait": False, "attempt": attempt, "cycle_id": cycle_id, "action": action,
            "result": None}


def _wait(cycle_id, action, attempt, request):
    if attempt + 1 >= core.MAX_ATTEMPTS["lock"]:
        raise ParkingError("lock_timeout", f"{action} waited {attempt + 1} polls for the lock")
    if action == "restore" and attempt == 0:
        now = _iso()
        _write_data_state(cycle_id, "restore:waiting", 0, now)
    return {"acquired": False, "wait": True, "attempt": attempt + 1, "cycle_id": cycle_id, "action": action,
            "result": None}


# --- inspect -------------------------------------------------------------------
def _describe_instance(cfg):
    reservations = call(awsio.ec2().describe_instances, InstanceIds=[cfg["instance_id"]])["Reservations"]
    return reservations[0]["Instances"][0]


def _inspect(event):
    cfg = awsio.config()
    cycle = _cycle(event["cycle_id"])
    execution_id = event["execution_id"]
    lock = get_item(awsio.LOCK_KEY)
    if not lock or lock.get("owner") != execution_id:
        raise LockLost("inspect without the lock")
    instance = _describe_instance(cfg)
    ec2 = awsio.ec2()
    attached_vols = awsio.describe_all(ec2.describe_volumes, "Volumes", Filters=[
        {"Name": "attachment.instance-id", "Values": [cfg["instance_id"]]}])
    live = awsio.describe_all(ec2.describe_volumes, "Volumes", Filters=[
        {"Name": f"tag:{core.TAG_INSTANCE}", "Values": [cfg["instance_id"]]},
        {"Name": f"tag:{core.TAG_PROJECT}", "Values": [cfg["project"]]}])
    attached = core.classify_attachments(instance, attached_vols, cfg)
    state = instance["State"]["Name"]
    action, mode, cycle_id = cycle["action"], cycle["mode"], cycle["cycle_id"]
    stop_ref = cycle.get("stop_ref")
    if stop_ref is None and state == "stopped" and action in ("park", "reconcile"):
        stop_ref = _iso()
        _update(_cycle_key(cycle_id), {"stop_ref": stop_ref})
    kind = action
    if action == "reconcile":
        kind = {"park": "park", "attach": "restore"}.get(core.decide_reconcile(instance, attached, live, cfg), "noop")
    if kind == "noop":
        plan = {"next": "noop", "reason": "nothing_to_reconcile", "outcome": "noop"}
    elif kind == "park":
        plan = core.plan_park(instance, attached, live, mode=mode, now=awsio.now(), cycle_id=cycle_id,
                              config=cfg, stop_ref=stop_ref)
    else:
        sizes = {role: int(call(awsio.ssm().get_parameter, Name=awsio.env(f"{role.upper()}_SIZE_PARAM"))
                           ["Parameter"]["Value"]) for role in core.ROLES}
        snaps = awsio.describe_all(ec2.describe_snapshots, "Snapshots", OwnerIds=["self"], Filters=[
            {"Name": f"tag:{core.TAG_INSTANCE}", "Values": [cfg["instance_id"]]},
            {"Name": f"tag:{core.TAG_PROJECT}", "Values": [cfg["project"]]},
            {"Name": f"tag:{core.TAG_PARKING}", "Values": [core.PARKING_VALUE]},
            {"Name": "status", "Values": ["completed"]}])
        by_role = {role: [s for s in snaps if core.tags_of(s).get(core.TAG_ROLE) == role] for role in core.ROLES}
        plan = core.plan_restore(instance, attached, live, by_role, sizes=sizes, rate=cycle["rate"],
                                 start=cycle["start"], config=cfg)
        if action == "reconcile":
            plan["start"] = False
    if plan["next"] == "wait_stopped":
        tries = cycle.get("wait_stopped_attempts", 0) + 1
        _update(_cycle_key(cycle_id), {"wait_stopped_attempts": tries})
        if tries >= core.MAX_ATTEMPTS["wait_stopped"]:
            raise ParkingError("instance_not_stopped", f"instance still {state} after {tries} checks")
    expected_op = "verify_only" if mode == "seed" else "verify_and_delete"
    if any(item["op"] != expected_op for item in plan.get("guard_items", [])):
        raise ParkingError("internal", "guard item does not match the cycle mode")
    _update(_cycle_key(cycle_id), {"plan": plan})
    _log("inspect", cycle_id=cycle_id, next=plan["next"], reason=plan.get("reason"))
    return plan


# --- pollers -------------------------------------------------------------------
def _volume_ids(cycle, *, pending_only=False):
    """role -> volume id that the restore attaches (created or live)."""
    created = cycle.get("created") or {}
    out = {}
    for role in core.ROLES:
        entry = (cycle.get("plan") or {}).get(role) or {}
        if pending_only and entry.get("source") == "attached":
            continue
        vid = created.get(role) or entry.get("volume_id")
        if vid:
            out[role] = vid
    return out


def _next_attempt(event, kind, code):
    attempt = int(event.get("attempt", 0)) + 1
    if attempt >= core.MAX_ATTEMPTS[kind]:
        raise ParkingError(code, f"gave up after {attempt} polls")
    return attempt


def _poll_detached(event):
    cfg = awsio.config()
    cycle = _cycle(event["cycle_id"])
    lock = _enter_phase(cycle, event["execution_id"], "park:detaching")
    preempted = bool(lock.get("preempt_requested"))
    if _describe_instance(cfg)["State"]["Name"] != "stopped":
        raise ParkingError("instance_started", "instance left the stopped state while detaching")
    volume_id = cycle["plan"][event["role"]]["volume_id"]
    volume = call(awsio.ec2().describe_volumes, VolumeIds=[volume_id])["Volumes"][0]
    done = volume["State"] == "available" and not volume.get("Attachments")
    attempt = int(event.get("attempt", 0)) + 1
    if not done and not preempted:
        attempt = _next_attempt(event, "detach", "detach_timeout")
    return {"attempt": attempt, "done": done, "preempted": preempted}


def _record_snapshots(event):
    cycle = _cycle(event["cycle_id"])
    by_volume = {(cycle["plan"].get(role) or {}).get("volume_id"): role for role in core.ROLES
                 if cycle["plan"].get(role)}
    recorded = []
    for item in event.get("snapshots") or []:
        role = by_volume.get(item.get("volume_id"))
        if role is None or not str(item.get("snapshot_id", "")).startswith("snap-"):
            raise ParkingError("internal", "snapshot does not belong to the cycle plan")
        recorded.append({"role": role, "volume_id": item["volume_id"], "snapshot_id": item["snapshot_id"]})
    if sorted(r["role"] for r in recorded) != sorted(by_volume.values()):
        raise ParkingError("internal", "snapshots do not cover the cycle plan")
    _update(_cycle_key(cycle["cycle_id"]), {"snapshots": recorded})
    cycle["snapshots"] = recorded
    prefix = "seed" if cycle["mode"] == "seed" else "park"
    _enter_phase(cycle, event["execution_id"], f"{prefix}:snapshotting")
    return {}


def _poll_snapshots(event):
    cycle = _cycle(event["cycle_id"])
    prefix = "seed" if cycle["mode"] == "seed" else "park"
    ids = [s["snapshot_id"] for s in cycle["snapshots"]]
    snaps = call(awsio.ec2().describe_snapshots, SnapshotIds=ids)["Snapshots"]
    if any(s["State"] == "error" for s in snaps):
        raise ParkingError("snapshot_error", ",".join(s["SnapshotId"] for s in snaps if s["State"] == "error"))
    progress = core.snapshot_progress(snaps)
    done = all(s["State"] == "completed" for s in snaps)
    lock = _enter_phase(cycle, event["execution_id"], f"{prefix}:snapshotting", progress)
    if lock.get("preempt_requested"):
        return {"attempt": int(event.get("attempt", 0)) + 1, "done": False, "preempted": True, "progress": progress}
    if done:
        lock = _enter_phase(cycle, event["execution_id"], f"{prefix}:verifying", progress, verifying=True)
        if lock.get("preempt_requested"):
            return {"attempt": int(event.get("attempt", 0)) + 1, "done": False, "preempted": True,
                    "progress": progress}
        return {"attempt": int(event.get("attempt", 0)) + 1, "done": True, "preempted": False, "progress": progress}
    return {"attempt": _next_attempt(event, "snapshots", "snapshot_timeout"), "done": False, "preempted": False,
            "progress": progress}


# --- restore -------------------------------------------------------------------
def _create_volumes(event):
    cfg = awsio.config()
    cycle = _cycle(event["cycle_id"])
    cycle_id = cycle["cycle_id"]
    _enter_phase(cycle, event["execution_id"], "restore:creating")
    created = dict(cycle.get("created") or {})
    for role in core.ROLES:
        entry = cycle["plan"][role]
        if entry["source"] != "snapshot":
            continue
        params = {
            "AvailabilityZone": cfg["availability_zone"], "Size": entry["size_gb"], "VolumeType": "gp3",
            "Encrypted": True, "KmsKeyId": cfg["kms_key_arn"], "SnapshotId": entry["snapshot_id"],
            "TagSpecifications": [{"ResourceType": "volume",
                                   "Tags": core.volume_tags(role, cycle_id, entry["snapshot_id"], cfg)}],
            "ClientToken": f"{cycle_id}-{role}",
        }
        if cycle.get("rate", 0) > 0:
            params["VolumeInitializationRate"] = cycle["rate"]
        created[role] = call(awsio.ec2().create_volume, **params)["VolumeId"]
    _update(_cycle_key(cycle_id), {"created": created})
    cycle["created"] = created
    attach = [{"role": role, "VolumeId": vid, "Device": cycle["plan"][role]["device"]}
              for role, vid in _volume_ids(cycle, pending_only=True).items()]
    return {"attach": attach}


def _poll_available(event):
    cycle = _cycle(event["cycle_id"])
    _enter_phase(cycle, event["execution_id"], "restore:creating")
    ids = list(_volume_ids(cycle, pending_only=True).values())
    volumes = call(awsio.ec2().describe_volumes, VolumeIds=ids)["Volumes"] if ids else []
    if any(v["State"] in ("error", "deleting", "deleted") for v in volumes):
        raise ParkingError("create_failed", ",".join(v["VolumeId"] for v in volumes if v["State"] != "available"))
    done = all(v["State"] == "available" for v in volumes)
    attempt = int(event.get("attempt", 0)) + 1
    if done:
        _enter_phase(cycle, event["execution_id"], "restore:attaching")
    else:
        attempt = _next_attempt(event, "available", "available_timeout")
    return {"attempt": attempt, "done": done, "preempted": False}


def _poll_attached(event):
    cfg = awsio.config()
    cycle = _cycle(event["cycle_id"])
    _enter_phase(cycle, event["execution_id"], "restore:attaching")
    mappings = {m["DeviceName"]: m.get("Ebs", {}) for m in _describe_instance(cfg).get("BlockDeviceMappings", [])}
    ids = _volume_ids(cycle)
    done = all(mappings.get(cycle["plan"][role]["device"], {}).get("VolumeId") == vid
               and mappings[cycle["plan"][role]["device"]].get("Status") == "attached" for role, vid in ids.items())
    attempt = int(event.get("attempt", 0)) + 1
    if done:
        if cycle["plan"].get("start"):
            _enter_phase(cycle, event["execution_id"], "restore:starting")
    else:
        attempt = _next_attempt(event, "attached", "attach_timeout")
    return {"attempt": attempt, "done": done, "preempted": False}


def _poll_running(event):
    cfg = awsio.config()
    cycle = _cycle(event["cycle_id"])
    _enter_phase(cycle, event["execution_id"], "restore:starting")
    instance = _describe_instance(cfg)
    state = instance["State"]["Name"]
    attempt = int(event.get("attempt", 0)) + 1
    if state == "running":
        return {"attempt": attempt, "done": True, "preempted": False}
    if state == "stopped" and int(event.get("attempt", 0)) >= 1:
        reason = (instance.get("StateReason") or {}).get("Code", "unknown")
        raise ParkingError("start_failed", f"instance went back to stopped ({reason})")
    return {"attempt": _next_attempt(event, "running", "start_timeout"), "done": False, "preempted": False}


# --- finish / abort / fail -------------------------------------------------------
def _finish(event):
    cycle = _cycle(event["cycle_id"])
    execution_id = event["execution_id"]
    lock = get_item(awsio.LOCK_KEY)
    if not lock or lock.get("owner") != execution_id:
        raise LockLost("finish without the lock")
    plan = cycle.get("plan") or {}
    outcome = plan.get("outcome", "noop")
    now = _iso()
    action = cycle["action"]
    terminal = {"started": "started", "attached": "attached", "parked": "parked", "seeded": "seeded"}.get(outcome)
    if outcome in ("already_running",):
        terminal = "started"
    if terminal is None and action == "restore" and outcome == "noop":
        terminal = "started"
    log = cycle.get("phase_log", [])
    durations = core.phase_durations(log, now)
    if terminal:
        _write_data_state(cycle["cycle_id"], terminal, 100, now)
    state_update = {"phase": terminal or (log[-1]["phase"] if log else "reconcile:inspecting"),
                    "progress": 100 if terminal else 0, "phase_started_at": now, "updated_at": now,
                    "cycle_id": cycle["cycle_id"], "action": action, "last_outcome": outcome, "last_error": None}
    if outcome == "parked":
        state_update["last_parked_at"] = now
    if outcome in ("started", "attached"):
        state_update["last_started_at"] = now
        state_update["volumes"] = {role: {"volume_id": vid, "state": "attached"}
                                   for role, vid in _volume_ids(cycle).items()}
    if outcome in ("parked", "seeded"):
        state_update["last_verified_snapshots"] = {s["role"]: s["snapshot_id"] for s in cycle.get("snapshots", [])}
        if outcome == "parked":
            state_update["volumes"] = {}
    _update(STATE_KEY, state_update)
    if outcome != "noop" or terminal:
        _update({"pk": f"history#{action}", "sk": f"{cycle['started_at']}#{cycle['cycle_id']}"},
                {"outcome": outcome, "started_at": cycle["started_at"], "finished_at": now,
                 "phase_durations_s": durations,
                 "sizes_gb": {r: (plan.get(r) or {}).get("size_gb", (plan.get(r) or {}).get("size")) for r in core.ROLES},
                 "volume_initialization_rate_mibps": cycle.get("rate", 0), "expires_at": _epoch() + TTL_HISTORY_S})
    _release(execution_id)
    changed = plan.get("next") in ("park", "attach") and action == "reconcile"
    notify = bool(cycle.get("taken_over")) or changed or outcome == "seeded"
    reasons = [r for r, on in (("a stale lock was recovered", cycle.get("taken_over")),
                               ("reconcile repaired a lost or partial cycle", changed),
                               ("seed completed", outcome == "seeded")) if on]
    out = _output(cycle["cycle_id"], action, outcome, cycle=cycle, durations=durations)
    _log("finish", cycle_id=cycle["cycle_id"], outcome=outcome, notify=notify)
    return {"output": out, "notify": notify,
            "subject": f"agent-host volume parking: {outcome} ({action})",
            "message": f"Volume parking {action} finished with outcome {outcome} (cycle {cycle['cycle_id']}): "
                       + "; ".join(reasons or ["no action needed"]) + "."}


def _abort(event):
    cycle = _cycle(event["cycle_id"])
    now = _iso()
    _write_data_state(cycle["cycle_id"], "aborted", 0, now)
    _update(STATE_KEY, {"phase": "aborted", "progress": 0, "phase_started_at": now, "updated_at": now,
                        "cycle_id": cycle["cycle_id"], "action": cycle["action"], "last_outcome": "aborted"})
    _release(event["execution_id"])
    _log("abort", cycle_id=cycle["cycle_id"])
    return {"output": _output(cycle["cycle_id"], cycle["action"], "aborted", cycle=cycle), "notify": False}


def _fail(event):
    state = event.get("state") or {}
    error = state.get("error") or {}
    code, message = core.error_code_of(error.get("Error", ""), error.get("Cause"))
    lock = state.get("lock") or {}
    cycle_id = lock.get("cycle_id")
    execution_id = event["execution_id"]
    at = None
    action = lock.get("action") or "unknown"
    if cycle_id:
        try:
            current = get_item(awsio.LOCK_KEY)
            if current is None or current.get("owner") == execution_id:
                cycle = get_item(_cycle_key(cycle_id)) or {}
                log = cycle.get("phase_log") or []
                at = log[-1]["phase"] if log else None
                now = _iso()
                _write_data_state(cycle_id, "failed", 0, now, at=at, err=code)
                _update(STATE_KEY, {"phase": "failed", "progress": 0, "phase_started_at": now, "updated_at": now,
                                    "cycle_id": cycle_id, "action": action, "last_outcome": "failed",
                                    "last_error": code})
                _release(execution_id)
        except (awsio.AwsCodeError, core.TransientAwsError, ParkingError, ValueError) as exc:
            _log("fail_state_write", error=str(exc))
    _log("fail", cycle_id=cycle_id, code=code)
    return {"subject": f"agent-host volume parking FAILED ({action})",
            "message": (f"Volume parking {action} failed with {code}"
                        + (f" while in {at}" if at else "") + f". Execution: {execution_id}. "
                        f"Volumes were left in place. Detail: {message[:300]}")[:1000]}


OPS = {
    "acquire": _acquire, "inspect": _inspect, "poll_detached": _poll_detached,
    "record_snapshots": _record_snapshots, "poll_snapshots": _poll_snapshots,
    "create_volumes": _create_volumes, "poll_available": _poll_available, "poll_attached": _poll_attached,
    "poll_running": _poll_running, "finish": _finish, "abort": _abort, "fail": _fail,
}


def handler(event, context=None):
    op = (event or {}).get("op")
    fn = OPS.get(op)
    if fn is None:
        raise ParkingError("internal", "unknown op")
    try:
        return fn(event)
    except awsio.AwsCodeError as exc:
        raise ParkingError("aws_error", exc.aws_code) from None
