"""Pure logic of the volume parking Step Function (#60).

No AWS calls and no boto3 import: everything here is deterministic and unit
tested. The Lambda handlers (ops.py, guard.py) read the world, call these
functions and apply the result.
"""
import hashlib
import re
from datetime import datetime, timezone

SCHEMA = 1
ROLES = ("root", "data")

# --- tags ------------------------------------------------------------------
TAG_PROJECT = "Project"
TAG_MANAGED_BY = "ManagedBy"
TAG_INSTANCE = "AgentHostInstance"
TAG_ROLE = "AgentHostRole"
TAG_CYCLE = "AgentHostCycle"
TAG_SOURCE_VOLUME = "AgentHostSourceVolume"
TAG_SOURCE_SNAPSHOT = "AgentHostSourceSnapshot"
TAG_STOP_REF = "AgentHostStopRef"
TAG_PARKING = "AgentHostParking"
TAG_VERIFIED = "AgentHostVerified"
MANAGED_BY = "agent-host-parking"
PARKING_VALUE = "cycle"
DATA_STATE_TAG = "DataState"

# --- phases and error codes (contract v1 for #61 and #62) --------------------
PHASES = (
    "restore:waiting", "restore:creating", "restore:attaching", "restore:starting",
    "park:detaching", "park:snapshotting", "park:verifying",
    "seed:snapshotting", "seed:verifying",
    "reconcile:inspecting",
    "parked", "seeded", "started", "attached", "aborted", "failed",
)
TERMINAL_PHASES = ("parked", "seeded", "started", "attached", "aborted", "failed")
ERROR_CODES = (
    "invalid_input", "disabled", "lock_timeout", "lock_lost", "instance_not_stopped",
    "instance_started", "unexpected_volumes", "missing_tags", "wrong_kms",
    "detach_timeout", "snapshot_error", "snapshot_timeout", "guard_rejected",
    "no_source_snapshot", "newer_unverified_snapshot", "ambiguous_volumes",
    "size_too_small", "create_failed", "available_timeout", "attach_timeout",
    "start_failed", "start_timeout", "delete_failed", "aws_error", "internal",
)
DATA_STATE_MAX = 256
_DATA_STATE_CHARS = re.compile(r"^[A-Za-z0-9 +\-=._:/@]*$")
_ISO_Z = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")
_CYCLE_RE = re.compile(r"^[A-Za-z0-9_-]{1,32}$")

# --- DynamoDB conditional expressions (the only ones the code uses) ----------
COND_LOCK_FREE = "attribute_not_exists(pk)"
COND_LOCK_OWNER = "#owner = :me"
COND_LOCK_TAKEOVER = "#owner = :old"
COND_LOCK_DELETE = "#owner = :me AND (#phase = :deleting OR #preempt = :false)"
# Atomic hand-off points between park and restore (see decide_lock).
COND_LOCK_PREEMPT = "#owner = :old AND #phase <> :deleting"
COND_LOCK_VERIFYING = "#owner = :me AND #preempt = :false"
PHASE_VERIFYING = "park:verifying"

# --- bounded loops: (seconds between polls, attempts) ------------------------
MAX_ATTEMPTS = {
    "lock": 80, "wait_stopped": 60, "detach": 60, "snapshots": 480,
    "available": 120, "attached": 60, "running": 60,
}

TRANSIENT_CODES = (
    "Throttling", "ThrottlingException", "RequestLimitExceeded", "InternalError",
    "InternalFailure", "ServiceUnavailable", "InternalServerError",
    "ProvisionedThroughputExceededException",
)

REQUESTERS = ("cli", "remote_start", "control_app", "schedule", "manual")
PARK_TRIGGERS = ("ec2-stopped", "manual")
RECONCILE_TRIGGERS = ("schedule", "manual")


class ParkingError(Exception):
    """Operational failure; str is '<code>: <detail without secrets>'."""

    def __init__(self, code, detail=""):
        self.code = code
        self.detail = detail
        super().__init__(f"{code}: {detail}" if detail else code)


class GuardRejected(Exception):
    """The delete guard refused; the volume stays alive."""

    def __init__(self, *reasons):
        self.reasons = list(reasons)
        super().__init__("guard_rejected: " + ",".join(self.reasons))


class TransientAwsError(Exception):
    """Throttling or a 5xx from AWS; the Step Function retries it."""


class LockLost(Exception):
    """The lock no longer belongs to this execution."""


# --- time --------------------------------------------------------------------
def parse_time(value):
    if value is None:
        return None
    if isinstance(value, datetime):
        return value if value.tzinfo else value.replace(tzinfo=timezone.utc)
    text = str(value)
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    parsed = datetime.fromisoformat(text)
    return parsed if parsed.tzinfo else parsed.replace(tzinfo=timezone.utc)


def iso(value):
    return parse_time(value).astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def tags_of(resource):
    return {t["Key"]: t["Value"] for t in (resource or {}).get("Tags") or []}


# --- identifiers and DataState ----------------------------------------------
_CYCLE_PREFIX = {"park": "p", "restore": "r", "reconcile": "c", "seed": "s"}


def make_cycle_id(action, execution_id, start_iso):
    stamp = parse_time(start_iso).astimezone(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    digest = hashlib.sha256(str(execution_id).encode()).hexdigest()[:6]
    return f"{_CYCLE_PREFIX[action]}-{stamp}-{digest}"


def format_data_state(*, phase, progress, since, updated, cycle, at=None, err=None):
    if phase not in PHASES:
        raise ValueError(f"unknown phase {phase!r}")
    if isinstance(progress, bool) or not isinstance(progress, int) or not 0 <= progress <= 100:
        raise ValueError("progress must be an integer 0-100")
    for name, value in (("since", since), ("updated", updated)):
        if not _ISO_Z.match(str(value)):
            raise ValueError(f"{name} must be ISO-8601 UTC with Z")
    if not _CYCLE_RE.match(str(cycle)):
        raise ValueError("invalid cycle id")
    parts = [f"v=1 phase={phase} progress={progress} since={since} updated={updated} cycle={cycle}"]
    if at is not None:
        if at not in PHASES:
            raise ValueError(f"unknown phase {at!r}")
        parts.append(f"at={at}")
    if err is not None:
        if err not in ERROR_CODES:
            raise ValueError(f"unknown error code {err!r}")
        parts.append(f"err={err}")
    value = " ".join(parts)
    if len(value) > DATA_STATE_MAX or not _DATA_STATE_CHARS.match(value):
        raise ValueError("DataState value out of bounds")
    return value


def parse_data_state(value):
    """Tolerant parser: {} when the value is absent, malformed or not v1."""
    try:
        pairs = dict(item.split("=", 1) for item in str(value).split(" ") if "=" in item)
    except ValueError:
        return {}
    if pairs.get("v") != "1":
        return {}
    out = dict(pairs)
    try:
        out["progress"] = int(out.get("progress", "0"))
    except ValueError:
        return {}
    return out


# --- request validation ------------------------------------------------------
def validate_rate(value, default=0):
    if value is None:
        return default
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise ParkingError("invalid_input", "volume_initialization_rate_mibps must be a number")
    if isinstance(value, float):
        if not value.is_integer():
            raise ParkingError("invalid_input", "volume_initialization_rate_mibps must be whole")
        value = int(value)
    if value != 0 and not 100 <= value <= 300:
        raise ParkingError("invalid_input", "volume_initialization_rate_mibps must be 0 or 100-300")
    return value


def validate_request(raw, default_rate=0):
    """Normalizes the execution input (contract v1, section 4.5)."""
    if not isinstance(raw, dict):
        raise ParkingError("invalid_input", "input must be an object")
    action = raw.get("action")
    if action not in ("park", "restore", "reconcile"):
        raise ParkingError("invalid_input", "unknown action")
    allowed = {
        "restore": {"action", "requested_by", "start", "volume_initialization_rate_mibps"},
        "park": {"action", "trigger", "mode", "event_id", "event_time"},
        "reconcile": {"action", "trigger"},
    }[action]
    extra = sorted(set(raw) - allowed)
    if extra:
        raise ParkingError("invalid_input", "unknown keys: " + ",".join(extra))
    if action == "restore":
        requested_by = raw.get("requested_by", "manual")
        start = raw.get("start", True)
        if requested_by not in REQUESTERS:
            raise ParkingError("invalid_input", "invalid requested_by")
        if not isinstance(start, bool):
            raise ParkingError("invalid_input", "start must be a boolean")
        return {"action": "restore", "requested_by": requested_by, "start": start,
                "rate": validate_rate(raw.get("volume_initialization_rate_mibps"), default_rate),
                "mode": "park"}
    if action == "park":
        trigger = raw.get("trigger", "manual")
        mode = raw.get("mode", "park")
        if trigger not in PARK_TRIGGERS or mode not in ("park", "seed"):
            raise ParkingError("invalid_input", "invalid trigger or mode")
        for key in ("event_id", "event_time"):
            if key in raw and (not isinstance(raw[key], str) or len(raw[key]) > 128):
                raise ParkingError("invalid_input", f"invalid {key}")
        return {"action": "park", "trigger": trigger, "mode": mode, "start": False, "rate": 0}
    trigger = raw.get("trigger", "manual")
    if trigger not in RECONCILE_TRIGGERS:
        raise ParkingError("invalid_input", "invalid trigger")
    return {"action": "reconcile", "trigger": trigger, "mode": "park", "start": False, "rate": 0}


def cycle_kind(request):
    """Prefix selector for make_cycle_id: seed is a park with mode=seed."""
    if request["action"] == "park" and request["mode"] == "seed":
        return "seed"
    return request["action"]


# --- tags written on resources ----------------------------------------------
def _base_tags(role, cycle_id, config):
    return {
        TAG_PROJECT: config["project"], TAG_MANAGED_BY: MANAGED_BY,
        TAG_INSTANCE: config["instance_id"], TAG_ROLE: role, TAG_CYCLE: cycle_id,
    }


def snapshot_tags(role, cycle_id, volume_id, stop_ref, config):
    tags = {"Name": f"{config['project']}-{role}-snap"}
    tags.update(_base_tags(role, cycle_id, config))
    tags.update({TAG_SOURCE_VOLUME: volume_id, TAG_STOP_REF: stop_ref, TAG_PARKING: PARKING_VALUE})
    return [{"Key": k, "Value": v} for k, v in tags.items()]


def volume_tags(role, cycle_id, snapshot_id, config):
    name = config["root_volume_name"] if role == "root" else config["data_volume_name"]
    tags = {"Name": name}
    tags.update(_base_tags(role, cycle_id, config))
    tags[TAG_SOURCE_SNAPSHOT] = snapshot_id
    return [{"Key": k, "Value": v} for k, v in tags.items()]


def owns(resource, role, config):
    """True when the resource carries this project, instance and role tags."""
    tags = tags_of(resource)
    return (tags.get(TAG_PROJECT) == config["project"]
            and tags.get(TAG_INSTANCE) == config["instance_id"]
            and tags.get(TAG_ROLE) == role)


def role_of(resource, config):
    tags = tags_of(resource)
    if tags.get(TAG_PROJECT) == config["project"] and tags.get(TAG_INSTANCE) == config["instance_id"]:
        return tags.get(TAG_ROLE) if tags.get(TAG_ROLE) in ROLES else None
    return None


# --- volumes of the instance -------------------------------------------------
def _attachment(volume, instance_id):
    for att in volume.get("Attachments") or []:
        if att.get("InstanceId") == instance_id and att.get("State") in (None, "attached", "attaching", "busy"):
            return att
    return None


def classify_attachments(instance, volumes, config):
    """Identifies the attached volumes by device.

    Returns {root, data, unexpected, bad_tags}. A volume on the root or data
    device must carry the project, instance and matching role tags; any other
    device attached to the instance is unexpected.
    """
    out = {"root": None, "data": None, "unexpected": [], "bad_tags": []}
    devices = {config["root_device"]: "root", config["data_device"]: "data"}
    for volume in volumes:
        att = _attachment(volume, instance["InstanceId"])
        if att is None:
            continue
        role = devices.get(att.get("Device"))
        if role is None:
            out["unexpected"].append(f"{volume['VolumeId']}@{att.get('Device')}")
        elif not owns(volume, role, config):
            out["bad_tags"].append(volume["VolumeId"])
        else:
            out[role] = volume
    return out


def _live_by_role(live, attached, config):
    """Unattached, tagged, usable volumes by role; ambiguity is an error."""
    found = {"root": [], "data": []}
    attached_ids = {v["VolumeId"] for v in (attached["root"], attached["data"]) if v}
    for volume in live:
        if volume["VolumeId"] in attached_ids or volume.get("State") in ("deleting", "deleted"):
            continue
        role = role_of(volume, config)
        if role is not None:
            found[role].append(volume)
    for role, items in found.items():
        if len(items) > 1 or (items and attached[role] is not None):
            raise ParkingError("ambiguous_volumes", f"{len(items)} extra {role} volumes besides the attached one")
    return {role: (items[0] if items else None) for role, items in found.items()}


def _check_attached(attached):
    if attached["unexpected"]:
        raise ParkingError("unexpected_volumes", ",".join(attached["unexpected"]))
    if attached["bad_tags"]:
        raise ParkingError("missing_tags", ",".join(attached["bad_tags"]))


def _check_kms(volume, config):
    if not volume.get("Encrypted") or volume.get("KmsKeyId") != config["kms_key_arn"]:
        raise ParkingError("wrong_kms", volume["VolumeId"])


# --- park --------------------------------------------------------------------
def plan_park(instance, attached, live, *, mode, now, cycle_id, config, stop_ref=None):
    """Plan for park (or seed). Never touches AWS.

    Returns a plan whose next is park, seed or noop. The detach order is root
    first (the ASL enforces it), snapshots cover every existing volume and the
    guard items go data before root.
    """
    state = instance["State"]["Name"]
    if state != "stopped":
        return {"next": "noop", "reason": "instance_not_stopped", "outcome": "noop"}
    _check_attached(attached)
    spare = _live_by_role(live, attached, config)
    volumes = {role: attached[role] or spare[role] for role in ROLES}
    if not any(volumes.values()):
        return {"next": "noop", "reason": "already_parked", "outcome": "noop"}
    for volume in volumes.values():
        if volume:
            _check_kms(volume, config)
    if mode == "seed":
        for role, volume in volumes.items():
            if volume is not None and attached[role] is None:
                raise ParkingError("unexpected_volumes", f"seed needs the {role} volume attached")
    stop_ref = stop_ref or iso(now)
    plan = {
        "next": "seed" if mode == "seed" else "park", "mode": mode, "stop_ref": stop_ref,
        "outcome": "seeded" if mode == "seed" else "parked", "start": False,
        "detach_root": mode != "seed" and attached["root"] is not None,
        "detach_data": mode != "seed" and attached["data"] is not None,
        "snapshot_requests": [], "guard_items": [],
    }
    devices = {"root": config["root_device"], "data": config["data_device"]}
    for role in ROLES:
        volume = volumes[role]
        plan[role] = None if volume is None else {
            "volume_id": volume["VolumeId"], "device": devices[role],
            "attached": attached[role] is not None, "size": volume["Size"],
            "source": "attached" if attached[role] is not None else "live",
        }
        if volume is not None:
            plan["snapshot_requests"].append({"request": {
                "VolumeId": volume["VolumeId"],
                "Description": f"agent-host parking {cycle_id} {role}",
                "TagSpecifications": [{
                    "ResourceType": "snapshot",
                    "Tags": snapshot_tags(role, cycle_id, volume["VolumeId"], stop_ref, config),
                }],
            }})
    for role in ("data", "root"):
        if volumes[role] is not None:
            plan["guard_items"].append({
                "op": "verify_only" if mode == "seed" else "verify_and_delete",
                "cycle_id": cycle_id, "role": role,
            })
    return plan


# --- restore -----------------------------------------------------------------
def select_snapshot(snapshots, *, role, instance_id, project, kms_key_arn, max_size_gb):
    """Newest verified snapshot of a role; never a silent rollback."""
    def usable(snap):
        tags = tags_of(snap)
        return (snap.get("State") == "completed" and snap.get("Encrypted")
                and snap.get("KmsKeyId") == kms_key_arn
                and tags.get(TAG_PROJECT) == project and tags.get(TAG_INSTANCE) == instance_id
                and tags.get(TAG_ROLE) == role
                # Only the cycle's own snapshots: a snapshot with tags copied from a cycle
                # volume (for example by DLM) is neither chosen nor a blocker (#63).
                and tags.get(TAG_MANAGED_BY) == MANAGED_BY and tags.get(TAG_PARKING) == PARKING_VALUE)

    def key(snap):
        return (parse_time(snap["StartTime"]), snap["SnapshotId"])

    pool = [s for s in snapshots if usable(s)]
    verified = [s for s in pool if TAG_VERIFIED in tags_of(s)]
    if not verified:
        raise ParkingError("no_source_snapshot", role)
    chosen = max(verified, key=key)
    if any(key(s) > key(chosen) for s in pool if TAG_VERIFIED not in tags_of(s)):
        raise ParkingError("newer_unverified_snapshot", f"{role}: a newer snapshot was never verified")
    if chosen["VolumeSize"] > max_size_gb:
        raise ParkingError("size_too_small", f"{role}: snapshot {chosen['VolumeSize']} GiB > {max_size_gb} GiB")
    return chosen


def plan_restore(instance, attached, live, snapshots_by_role, *, sizes, rate, start, config):
    state = instance["State"]["Name"]
    if state in ("shutting-down", "terminated"):
        raise ParkingError("instance_not_stopped", state)
    if state == "stopping":
        return {"next": "wait_stopped", "outcome": "noop"}
    _check_attached(attached)
    spare = _live_by_role(live, attached, config)
    plan = {"start": bool(start), "rate": rate, "root": None, "data": None}
    devices = {"root": config["root_device"], "data": config["data_device"]}
    for role in ROLES:
        entry = {"device": devices[role], "volume_id": None, "snapshot_id": None, "size_gb": sizes[role]}
        if attached[role] is not None:
            vol = attached[role]
            entry.update(source="attached", volume_id=vol["VolumeId"], size_gb=vol["Size"])
        elif spare[role] is not None:
            vol = spare[role]
            entry.update(source="live", volume_id=vol["VolumeId"], size_gb=vol["Size"])
        elif state in ("running", "pending"):
            raise ParkingError("unexpected_volumes", f"running instance without a {role} volume")
        else:
            snap = select_snapshot(
                snapshots_by_role.get(role, []), role=role, instance_id=config["instance_id"],
                project=config["project"], kms_key_arn=config["kms_key_arn"], max_size_gb=sizes[role])
            entry.update(source="snapshot", snapshot_id=snap["SnapshotId"])
        plan[role] = entry
    if state in ("running", "pending"):
        if all(plan[r]["source"] == "attached" for r in ROLES):
            plan.update(next="noop", reason="already_running", outcome="already_running", start=False)
        else:
            plan.update(next="attach", outcome="attached", start=False)
        return plan
    plan.update(next="restore", outcome="started" if start else "attached")
    return plan


def decide_reconcile(instance, attached, live, config):
    """park | attach | noop. Never starts the instance, never deletes."""
    state = instance["State"]["Name"]
    _check_attached(attached)
    spare = _live_by_role(live, attached, config)
    if state == "stopped":
        has = any(attached[r] or spare[r] for r in ROLES)
        return "park" if has else "noop"
    if state in ("running", "pending") and attached["root"] is not None and attached["data"] is None \
            and spare["data"] is not None:
        return "attach"
    return "noop"


# --- the delete guard --------------------------------------------------------
def evaluate_guard(*, role, cycle_id, volume, snapshot, instance, cycle, lock,
                   execution_id, now, op, config):
    """Reasons to refuse deleting the volume; an empty list means OK."""
    why = []
    plan_entry = (cycle.get("plan") or {}).get(role) or {}
    cycle_snap = next((s for s in cycle.get("snapshots") or [] if s.get("role") == role), {})
    stop_ref = parse_time(cycle.get("stop_ref")) if cycle.get("stop_ref") else None
    start_time = parse_time(snapshot.get("StartTime")) if snapshot.get("StartTime") else None
    now = parse_time(now)

    if snapshot.get("State") != "completed":
        why.append("snapshot_not_completed")
    if snapshot.get("Progress") != "100%":
        why.append("snapshot_progress")
    vid = volume.get("VolumeId")
    if not (snapshot.get("VolumeId") == vid == plan_entry.get("volume_id") == cycle_snap.get("volume_id")):
        why.append("volume_mismatch")
    if not snapshot.get("SnapshotId") or snapshot.get("SnapshotId") != cycle_snap.get("snapshot_id"):
        why.append("snapshot_mismatch")
    if stop_ref is None:
        why.append("stop_ref_missing")
    else:
        if start_time is None or start_time <= stop_ref:
            why.append("snapshot_not_after_stop_ref")
        if stop_ref > now:
            why.append("stop_ref_in_future")
    if not snapshot.get("Encrypted"):
        why.append("snapshot_not_encrypted")
    elif snapshot.get("KmsKeyId") != config["kms_key_arn"]:
        why.append("snapshot_wrong_kms")
    stags = tags_of(snapshot)
    if not (owns(snapshot, role, config) and stags.get(TAG_CYCLE) == cycle_id):
        why.append("snapshot_tags")
    if not owns(volume, role, config):
        why.append("volume_tags")
    if snapshot.get("VolumeSize") != volume.get("Size"):
        why.append("size_mismatch")
    if instance["State"]["Name"] != "stopped":
        why.append("instance_not_stopped")
    launch = parse_time(instance.get("LaunchTime"))
    if stop_ref is not None and (launch is None or launch >= stop_ref):
        why.append("instance_started_after_stop_ref")
    mapped = {(m.get("Ebs") or {}).get("VolumeId") for m in instance.get("BlockDeviceMappings") or []}
    if op == "verify_and_delete":
        if volume.get("State") != "available":
            why.append("volume_not_available")
        if volume.get("Attachments"):
            why.append("volume_attached")
        if vid in mapped:
            why.append("volume_in_block_mappings")
    elif op == "verify_only":
        atts = volume.get("Attachments") or []
        if volume.get("State") != "in-use" or not any(
                a.get("InstanceId") == instance["InstanceId"] and a.get("Device") == plan_entry.get("device")
                for a in atts):
            why.append("volume_not_attached_at_plan_device")
    else:
        why.append("invalid_op")
    if lock.get("owner") != execution_id:
        why.append("lock_owner")
    if lock.get("cycle_id") != cycle_id:
        why.append("lock_cycle")
    return why


# --- lock --------------------------------------------------------------------
def decide_lock(action, execution_id, lock, owner_status):
    """What an execution does against the existing lock item (section 4.4).

    Returns {decision: acquire|takeover|wait|skip, reason, preempt}.
    """
    if lock.get("owner") == execution_id:
        return {"decision": "acquire", "reason": "same_owner", "preempt": False}
    if owner_status != "RUNNING":
        return {"decision": "takeover", "reason": "stale_lock", "preempt": False}
    owner_action = lock.get("action")
    if action != "restore":
        return {"decision": "skip", "reason": "busy", "preempt": False}
    if owner_action == "restore":
        return {"decision": "skip", "reason": "already_in_progress", "preempt": False}
    if owner_action == "reconcile" or lock.get("phase") == PHASE_VERIFYING:
        return {"decision": "wait", "reason": "owner_busy", "preempt": False}
    return {"decision": "wait", "reason": "preempting", "preempt": True}


# --- progress and durations --------------------------------------------------
def phase_durations(phase_log, finished_at):
    """Seconds spent in each non-terminal phase of the log."""
    out = {}
    end = parse_time(finished_at)
    for i, entry in enumerate(phase_log):
        nxt = parse_time(phase_log[i + 1]["at"]) if i + 1 < len(phase_log) else end
        if entry["phase"] in TERMINAL_PHASES:
            continue
        out[entry["phase"]] = out.get(entry["phase"], 0) + max(0, int((nxt - parse_time(entry["at"])).total_seconds()))
    return out


def snapshot_progress(snapshots):
    """Average Progress weighted by VolumeSize, rounded to an integer."""
    total = sum(s.get("VolumeSize", 0) for s in snapshots)
    if not snapshots or total <= 0:
        return 0
    done = sum(int(str(s.get("Progress", "0%")).rstrip("%") or 0) * s.get("VolumeSize", 0) for s in snapshots)
    return min(100, int(done / total + 0.5))


def error_code_of(error_name, cause):
    """Maps a Step Functions Error/Cause pair to a DataState error code."""
    import json
    message = ""
    try:
        message = json.loads(cause).get("errorMessage", "") if cause else ""
    except (ValueError, AttributeError):
        message = str(cause or "")
    code = message.split(":", 1)[0].strip()
    if error_name == "ParkingError" and code in ERROR_CODES:
        return code, message
    return {"GuardRejected": "guard_rejected", "LockLost": "lock_lost",
            "TransientAwsError": "aws_error"}.get(error_name, "internal"), message
