"""AWS operations of the control app.

Only fixed calls on the single configured instance, three fixed SSM documents
and, with volume parking (#58), a fixed restore input to one state machine,
read-only state/history items of one DynamoDB table, snapshot metadata, and one
fixed one-shot schedule in one group. Nothing here accepts a command string.
"""

import json
import os
import re
import secrets
import time
from datetime import datetime, timezone

import boto3
import parking
from botocore.exceptions import ClientError

TERMINAL_STATUSES = {
    "Success",
    "Failed",
    "Cancelled",
    "TimedOut",
    "Undeliverable",
    "Terminated",
}
POLL_INTERVAL_SECONDS = 0.5
MAX_STDOUT_BYTES = 4096

SFN_ARN_RE = re.compile(r"^arn:aws[a-z-]*:states:[a-z0-9-]{1,32}:[0-9]{12}:stateMachine:[A-Za-z0-9_-]{1,80}$")
DATA_STATE_RE = re.compile(r"^v=1 [A-Za-z0-9 +\-=._:/@]{1,252}$")
PHASE_RE = re.compile(r"^[a-z]{1,16}(:[a-z]{1,16})?$")
RESTORE_INPUT = json.dumps({"action": "restore", "requested_by": "control_app"}, separators=(",", ":"))
RECONCILE_INPUT = json.dumps({"action": "reconcile", "trigger": "manual"}, separators=(",", ":"))
SCHEDULE_INPUT_BASE = {"action": "restore", "requested_by": "schedule"}
DDB_STATE_KEY = {"pk": {"S": "state"}, "sk": {"S": "current"}}
HISTORY_PROJECTION = "#o, #pd, #sz, #r, #sa, #fa"
HISTORY_NAMES = {"#o": "outcome", "#pd": "phase_durations_s", "#sz": "sizes_gb",
                 "#r": "volume_initialization_rate_mibps", "#sa": "started_at", "#fa": "finished_at"}
TRANSITION_RE = re.compile(r"\((\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) GMT\)")

# Replaceable in tests.
sleep = time.sleep
monotonic = time.monotonic
gmtime = time.gmtime
token_hex = secrets.token_hex

_clients = {}
_cache = {}  # key -> (monotonic_at, value); errors are never cached


def _env(name):
    return os.environ[name]


def reset():
    _clients.clear()
    _cache.clear()


def _cached(key, ttl, fetch):
    now = monotonic()
    hit = _cache.get(key)
    if hit is not None and now - hit[0] < ttl:
        return hit[1]
    value = fetch()
    _cache[key] = (now, value)
    return value


def _client(name):
    if name not in _clients:
        _clients[name] = boto3.client(name, region_name=os.environ.get("AWS_REGION"))
    return _clients[name]


def parking_arn():
    return os.environ.get("PARKING_STATE_MACHINE_ARN", "")


def _tag_value(tags, key):
    for tag in tags or []:
        if tag.get("Key") == key and isinstance(tag.get("Value"), str):
            return tag["Value"]
    return None


def _transition_epoch(reason):
    """Epoch of "... (YYYY-MM-DD HH:MM:SS GMT)" in StateTransitionReason, or None."""
    match = TRANSITION_RE.search(reason) if isinstance(reason, str) else None
    if not match:
        return None
    parsed = datetime.strptime(match.group(1), "%Y-%m-%d %H:%M:%S")
    return int(parsed.replace(tzinfo=timezone.utc).timestamp())


def data_state(tags):
    """{"phase", "progress"} from the DataState tag (#60 v1), or None."""
    for tag in tags or []:
        if tag.get("Key") != "DataState":
            continue
        value = tag.get("Value")
        if not isinstance(value, str) or not DATA_STATE_RE.match(value):
            return None
        fields = dict(part.split("=", 1) for part in value.split(" ") if "=" in part)
        phase = fields.get("phase", "")
        if not PHASE_RE.match(phase):
            return None
        progress = fields.get("progress", "")
        progress = int(progress) if progress.isdigit() and len(progress) <= 3 and int(progress) <= 100 else None
        return {"phase": phase, "progress": progress}
    return None


def get_parameter(name):
    response = _client("ssm").get_parameter(Name=name, WithDecryption=True)
    return response["Parameter"]["Value"]


def describe():
    instance_id = _env("INSTANCE_ID")
    response = _client("ec2").describe_instances(InstanceIds=[instance_id])
    reservations = response.get("Reservations") or []
    if not reservations or not reservations[0].get("Instances"):
        return {"id": instance_id, "state": "unknown", "launch_time": None,
                "uptime_seconds": None, "pinned": False, "data_state": None,
                "data_state_raw": None, "state_since": None}
    instance = reservations[0]["Instances"][0]
    state = instance.get("State", {}).get("Name", "unknown")
    launch = instance.get("LaunchTime")
    uptime = None
    launch_iso = None
    if isinstance(launch, datetime):
        launch_iso = launch.isoformat()
        if state == "running":
            if launch.tzinfo is None:
                launch = launch.replace(tzinfo=timezone.utc)
            uptime = max(0, int((datetime.now(timezone.utc) - launch).total_seconds()))
    pinned = any(
        tag.get("Key") == "IdleShutdown" and tag.get("Value") == "disabled"
        for tag in instance.get("Tags") or []
    )
    return {"id": instance_id, "state": state, "launch_time": launch_iso,
            "uptime_seconds": uptime, "pinned": pinned,
            "data_state": data_state(instance.get("Tags")),
            "data_state_raw": _tag_value(instance.get("Tags"), "DataState"),
            "state_since": _transition_epoch(instance.get("StateTransitionReason"))}


def ssm_ping():
    try:
        response = _client("ssm").describe_instance_information(
            Filters=[{"Key": "InstanceIds", "Values": [_env("INSTANCE_ID")]}]
        )
        infos = response.get("InstanceInformationList") or []
        if infos:
            return infos[0].get("PingStatus") or "unknown"
    except Exception:  # noqa: BLE001 - status must survive SSM problems
        pass
    return "unknown"


def start_direct():
    # The only direct StartInstances; app._start reaches it only without volume parking.
    _client("ec2").start_instances(InstanceIds=[_env("INSTANCE_ID")])


def start_restore(rate_mibps=0):
    """Start a restore execution unless one is RUNNING. "started" | "in_progress".

    The input is built from fixed fields; rate_mibps comes from the configuration.
    """
    assert rate_mibps == 0 or 100 <= rate_mibps <= 300
    if rate_mibps:
        payload = json.dumps(
            {"action": "restore", "requested_by": "control_app",
             "volume_initialization_rate_mibps": rate_mibps},
            separators=(",", ":"),
        )
    else:
        payload = RESTORE_INPUT
    return _start_execution("restore", payload)


def start_reconcile():
    """Fixed reconcile input; "started" | "in_progress"."""
    return _start_execution("reconcile", RECONCILE_INPUT)


def _start_execution(kind, payload):
    arn = parking_arn()
    sfn = _client("stepfunctions")
    running = sfn.list_executions(stateMachineArn=arn, statusFilter="RUNNING", maxResults=20)
    if any(str(e.get("name", "")).startswith(kind + "-") for e in running.get("executions") or []):
        return "in_progress"
    name = "%s-control_app-%s-%s" % (kind, time.strftime("%Y%m%dT%H%M%SZ", gmtime()), token_hex(2))
    try:
        sfn.start_execution(stateMachineArn=arn, name=name, input=payload)
    except ClientError as error:
        if error.response.get("Error", {}).get("Code") == "ExecutionAlreadyExists":
            return "in_progress"
        raise
    return "started"


# --- volume parking reads and the one-shot schedule (#62) ------------------------------
def parking_state():
    table = _env("PARKING_TABLE_NAME")
    return _cached("state", 30, lambda: _client("dynamodb").get_item(
        TableName=table, Key=DDB_STATE_KEY,
        ProjectionExpression="#lv, #lp, #ls, #le, #lo",
        ExpressionAttributeNames={"#lv": "last_verified_snapshots", "#lp": "last_parked_at",
                                  "#ls": "last_started_at", "#le": "last_error", "#lo": "last_outcome"},
    ).get("Item") or {})


def parking_history(action):
    assert action in ("restore", "park")
    table = _env("PARKING_TABLE_NAME")
    return _cached("history#" + action, 60, lambda: _client("dynamodb").query(
        TableName=table, KeyConditionExpression="pk = :pk",
        ExpressionAttributeValues={":pk": {"S": "history#" + action}},
        ProjectionExpression=HISTORY_PROJECTION, ExpressionAttributeNames=HISTORY_NAMES,
        ScanIndexForward=False, Limit=10,
    ).get("Items") or [])


def cycle_snapshots(cycle_id):
    """Snapshots of one park cycle (live progress). cycle_id is validated by the caller."""
    assert parking.CYCLE_RE.match(cycle_id)
    return _cached("cycle#" + cycle_id, 15, lambda: _client("ec2").describe_snapshots(
        OwnerIds=["self"],
        Filters=[{"Name": "tag:AgentHostCycle", "Values": [cycle_id]},
                 {"Name": "tag:AgentHostInstance", "Values": [_env("INSTANCE_ID")]}],
    ).get("Snapshots") or [])


def snapshots_by_id(snapshot_ids):
    """snapshot_ids are validated with parking.SNAP_RE by the caller (max 2)."""
    ids = list(snapshot_ids)
    assert 0 < len(ids) <= 2 and all(parking.SNAP_RE.match(i) for i in ids)
    return _client("ec2").describe_snapshots(OwnerIds=["self"], SnapshotIds=ids).get("Snapshots") or []


def get_schedule():
    try:
        return _client("scheduler").get_schedule(Name=parking.SCHEDULE_NAME, GroupName=_env("SCHEDULE_GROUP"))
    except ClientError as error:
        if error.response.get("Error", {}).get("Code") == "ResourceNotFoundException":
            return None
        raise


def create_schedule(expression, description, rate_mibps):
    """expression comes only from parking.validate_schedule; the input is fixed."""
    assert rate_mibps == 0 or 100 <= rate_mibps <= 300
    payload = dict(SCHEDULE_INPUT_BASE)
    if rate_mibps:
        payload["volume_initialization_rate_mibps"] = rate_mibps
    _client("scheduler").create_schedule(
        Name=parking.SCHEDULE_NAME,
        GroupName=_env("SCHEDULE_GROUP"),
        ScheduleExpression=expression,
        ScheduleExpressionTimezone="UTC",
        FlexibleTimeWindow={"Mode": "OFF"},
        ActionAfterCompletion="DELETE",
        State="ENABLED",
        Description=description,
        Target={
            "Arn": parking_arn(),
            "RoleArn": _env("SCHEDULER_ROLE_ARN"),
            "Input": json.dumps(payload, separators=(",", ":")),
            "RetryPolicy": {"MaximumEventAgeInSeconds": 3600, "MaximumRetryAttempts": 3},
        },
    )


def delete_schedule():
    """True when a schedule was deleted, False when there was none."""
    try:
        _client("scheduler").delete_schedule(Name=parking.SCHEDULE_NAME, GroupName=_env("SCHEDULE_GROUP"))
        return True
    except ClientError as error:
        if error.response.get("Error", {}).get("Code") == "ResourceNotFoundException":
            return False
        raise


def stop_force():
    # No Force flag: "force" only means "skip the pre-stop hook".
    _client("ec2").stop_instances(InstanceIds=[_env("INSTANCE_ID")])


def set_pin(pinned):
    _client("ec2").create_tags(
        Resources=[_env("INSTANCE_ID")],
        Tags=[{"Key": "IdleShutdown", "Value": "disabled" if pinned else "enabled"}],
    )


def send(doc, parameters=None):
    allowed = {_env("DOC_STATUS"), _env("DOC_HOLD"), _env("DOC_STOP")}
    assert doc in allowed, "only the fixed documents may be sent"
    response = _client("ssm").send_command(
        InstanceIds=[_env("INSTANCE_ID")],
        DocumentName=doc,
        Parameters=parameters or {},
        TimeoutSeconds=30,
    )
    return response["Command"]["CommandId"]


def wait_result(command_id, deadline_s=10):
    """Poll only the CommandId we created. None when the deadline passes."""
    started = monotonic()
    while True:
        try:
            response = _client("ssm").get_command_invocation(
                CommandId=command_id, InstanceId=_env("INSTANCE_ID")
            )
            status = response.get("Status")
            if status in TERMINAL_STATUSES:
                stdout = (response.get("StandardOutputContent") or "")[:MAX_STDOUT_BYTES]
                return status, response.get("ResponseCode"), stdout
        except ClientError as error:
            if error.response.get("Error", {}).get("Code") != "InvocationDoesNotExist":
                raise
        if monotonic() - started >= deadline_s:
            return None
        sleep(POLL_INTERVAL_SECONDS)


def _uint(value):
    return isinstance(value, int) and not isinstance(value, bool) and value >= 0


def _word(value):
    return isinstance(value, str) and 0 < len(value) <= 32


def parse_status(stdout):
    """Allowlisted view of the host status line, or None when invalid."""
    try:
        line = (stdout or "")[:MAX_STDOUT_BYTES].strip().splitlines()[0]
        raw = json.loads(line)
    except (IndexError, ValueError):
        return None
    if not isinstance(raw, dict):
        return None
    if not (_uint(raw.get("now")) and _uint(raw.get("boot_time"))):
        return None
    if raw.get("health") not in ("healthy", "unhealthy", "missing"):
        return None
    limits_raw = raw.get("limits")
    limit_keys = ("idle_limit_min", "boot_grace_min", "warn_min", "max_uptime_hours")
    if not isinstance(limits_raw, dict) or not all(_uint(limits_raw.get(k)) for k in limit_keys):
        return None
    state = None
    state_raw = raw.get("state")
    if isinstance(state_raw, dict):
        state = {}
        for key in ("idle_seconds", "hold_until", "uptime_seconds", "updated_at"):
            state[key] = state_raw.get(key) if _uint(state_raw.get(key)) else None
        for key in ("decision", "reason", "runtime"):
            state[key] = state_raw.get(key) if _word(state_raw.get(key)) else None
        state["pinned"] = state_raw["pinned"] if isinstance(state_raw.get("pinned"), bool) else None
    return {
        "now": raw["now"],
        "boot_time": raw["boot_time"],
        "health": raw["health"],
        "state": state,
        "hold_until": raw["hold_until"] if _uint(raw.get("hold_until")) else 0,
        "limits": {k: limits_raw[k] for k in limit_keys},
    }


def parse_hold(stdout):
    try:
        raw = json.loads((stdout or "")[:MAX_STDOUT_BYTES].strip().splitlines()[0])
    except (IndexError, ValueError):
        return None
    if isinstance(raw, dict) and _uint(raw.get("hold_until")):
        return raw["hold_until"]
    return None
