"""AWS operations of the control app.

Only fixed calls on the single configured instance and three fixed SSM
documents. Nothing here accepts a command string.
"""

import json
import os
import time
from datetime import datetime, timezone

import boto3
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

# Replaceable in tests.
sleep = time.sleep
monotonic = time.monotonic

_clients = {}


def _env(name):
    return os.environ[name]


def reset():
    _clients.clear()


def _client(name):
    if name not in _clients:
        _clients[name] = boto3.client(name, region_name=os.environ.get("AWS_REGION"))
    return _clients[name]


def get_parameter(name):
    response = _client("ssm").get_parameter(Name=name, WithDecryption=True)
    return response["Parameter"]["Value"]


def describe():
    instance_id = _env("INSTANCE_ID")
    response = _client("ec2").describe_instances(InstanceIds=[instance_id])
    reservations = response.get("Reservations") or []
    if not reservations or not reservations[0].get("Instances"):
        return {"id": instance_id, "state": "unknown", "launch_time": None,
                "uptime_seconds": None, "pinned": False}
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
            "uptime_seconds": uptime, "pinned": pinned}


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


def start():
    _client("ec2").start_instances(InstanceIds=[_env("INSTANCE_ID")])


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
    waited = 0.0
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
        if waited >= deadline_s:
            return None
        sleep(POLL_INTERVAL_SECONDS)
        waited += POLL_INTERVAL_SECONDS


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
