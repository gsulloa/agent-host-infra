"""Phone control app: static PWA plus a small JSON API behind a Function URL.

The Function URL is public by design (auth type NONE). Every /api/* route
except the login enforces a signed session cookie, and every mutating route
also enforces same-origin JSON headers. Nothing from the request (headers,
cookies, body, query string) or from SSM output is ever logged.
"""

import base64
import json
import math
import os
import re
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

import auth
import ops
import parking
from botocore.exceptions import BotoCoreError, ClientError

APP_VERSION = "6"

MAX_BODY_BYTES = 1024
HOST_CACHE_SECONDS = 10
READY_STATES = ("running",)

SECURITY_HEADERS = {
    "content-security-policy": (
        "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; "
        "connect-src 'self'; manifest-src 'self'; worker-src 'self'; base-uri 'none'; "
        "form-action 'self'; frame-ancestors 'none'"
    ),
    "strict-transport-security": "max-age=31536000",
    "x-content-type-options": "nosniff",
    "referrer-policy": "no-referrer",
    "x-frame-options": "DENY",
    "permissions-policy": "camera=(), microphone=(), geolocation=()",
}

STATIC_DIR = Path(__file__).resolve().parent / "static"
_STATIC_FILES = {
    "/": ("index.html", "text/html; charset=utf-8", "no-cache"),
    "/index.html": ("index.html", "text/html; charset=utf-8", "no-cache"),
    "/app.js": ("app.js", "text/javascript; charset=utf-8", "public, max-age=300"),
    "/app.css": ("app.css", "text/css; charset=utf-8", "public, max-age=300"),
    "/manifest.webmanifest": (
        "manifest.webmanifest",
        "application/manifest+json",
        "public, max-age=300",
    ),
    "/sw.js": ("sw.js", "text/javascript; charset=utf-8", "no-cache"),
    "/icons/icon-192.png": ("icons/icon-192.png", "image/png", "public, max-age=300"),
    "/icons/icon-512.png": ("icons/icon-512.png", "image/png", "public, max-age=300"),
    "/icons/maskable-512.png": ("icons/maskable-512.png", "image/png", "public, max-age=300"),
    "/icons/apple-touch-icon-180.png": (
        "icons/apple-touch-icon-180.png",
        "image/png",
        "public, max-age=300",
    ),
}

API_METHODS = {
    "/api/session": {"POST", "DELETE"},
    "/api/status": {"GET"},
    "/api/host": {"GET"},
    "/api/start": {"POST"},
    "/api/stop": {"POST"},
    "/api/hold": {"POST"},
    "/api/pin": {"PUT"},
    "/api/connect": {"GET"},
    "/api/parking": {"GET"},
    "/api/schedule": {"PUT", "DELETE"},
    "/api/reconcile": {"POST"},
}
PARKING_ROUTES = ("/api/parking", "/api/schedule", "/api/reconcile")
MUTATING = {"POST", "PUT", "DELETE"}

LOG_KEYS = {
    "event", "action", "result", "http_status", "duration_ms", "source_ip",
    "request_id", "hold_seconds", "pinned", "code", "restore", "fast", "schedule", "reconcile",
}


def _load_static():
    files = {}
    for path, (name, content_type, cache) in _STATIC_FILES.items():
        # Paths come from the fixed table above, never from the request.
        file = STATIC_DIR / name
        if not file.is_file():
            continue
        data = file.read_bytes()
        binary = content_type == "image/png"
        files[path] = {
            "body": base64.b64encode(data).decode("ascii") if binary else data.decode("utf-8"),
            "base64": binary,
            "content_type": content_type,
            "cache": cache,
        }
    return files


STATIC = _load_static()

_host_cache = {"at": None, "body": None}


def log(**fields):
    line = {k: v for k, v in fields.items() if k in LOG_KEYS}
    sys.stdout.write(json.dumps(line, separators=(",", ":")) + "\n")


class Reply(Exception):
    """Short-circuit with an HTTP response."""

    def __init__(self, status, body=None, cookies=None):
        super().__init__(status)
        self.status = status
        self.body = body
        self.cookies = cookies


def _json_response(status, body, cookies=None):
    response = {
        "statusCode": status,
        "headers": {
            **SECURITY_HEADERS,
            "content-type": "application/json",
            "cache-control": "no-store",
        },
        "body": "" if body is None else json.dumps(body, separators=(",", ":")),
    }
    if cookies:
        response["cookies"] = list(cookies)
    return response


def _static_response(entry):
    return {
        "statusCode": 200,
        "headers": {
            **SECURITY_HEADERS,
            "content-type": entry["content_type"],
            "cache-control": entry["cache"],
        },
        "body": entry["body"],
        "isBase64Encoded": entry["base64"],
    }


def _positive_float(name, allow_zero):
    value = float(os.environ[name])
    if not math.isfinite(value) or value < 0 or (value == 0 and not allow_zero):
        raise ValueError(name)
    return value


def _int_in(name, low, high):
    value = float(os.environ[name])
    if not value.is_integer() or not low <= value <= high:
        raise ValueError(name)
    return int(value)


TABLE_NAME_RE = re.compile(r"^[A-Za-z0-9_.-]{3,255}$")
GROUP_NAME_RE = re.compile(r"^[A-Za-z0-9_.-]{1,64}$")
ROLE_ARN_RE = re.compile(r"^arn:aws[a-z-]*:iam::[0-9]{12}:role/[A-Za-z0-9+=,.@_-]{1,64}$")


def _load_parking_config(cfg):
    """Volume parking UX settings (#62); only read with parking enabled. Raises ValueError."""
    for key, name, pattern in (
        ("table", "PARKING_TABLE_NAME", TABLE_NAME_RE),
        ("schedule_group", "SCHEDULE_GROUP", GROUP_NAME_RE),
        ("scheduler_role_arn", "SCHEDULER_ROLE_ARN", ROLE_ARN_RE),
    ):
        cfg[key] = os.environ[name]
        if not pattern.match(cfg[key]):
            raise ValueError(name)
    cfg["schedule_max_days"] = _int_in("SCHEDULE_MAX_DAYS", 1, 14)
    cfg["fast_rate"] = _int_in("FAST_START_RATE_MIBPS", 100, 300)
    cfg["init_usd_per_gib"] = (
        _positive_float("VOLUME_INIT_USD_PER_GIB", True) if os.environ["VOLUME_INIT_USD_PER_GIB"] else None
    )
    cfg["snapshot_gb_month_usd"] = _positive_float("SNAPSHOT_GB_MONTH_USD", True)
    if os.environ["READY_EMAIL"] not in ("0", "1"):
        raise ValueError("READY_EMAIL")
    cfg["ready_email"] = os.environ["READY_EMAIL"] == "1"


def load_config():
    """Validated environment, or None when misconfigured."""
    try:
        cfg = {
            "instance_id": os.environ["INSTANCE_ID"],
            "token_param": os.environ["TOKEN_PARAM_NAME"],
            "key_param": os.environ["SESSION_KEY_PARAM_NAME"],
            "host_alias": os.environ["HOST_ALIAS"],
            "region": os.environ["AWS_REGION"],
            "hourly_usd": _positive_float("HOURLY_USD", True),
            "ebs_gb": _positive_float("EBS_GB", False),
            "ebs_gb_month_usd": _positive_float("EBS_GB_MONTH_USD", True),
            "max_uptime_hours": _positive_float("MAX_UPTIME_HOURS", True),
            "max_hold_hours": _int_in("MAX_HOLD_HOURS", 1, 12),
            "session_days": _int_in("SESSION_DAYS", 1, 90),
            "ports": [p for p in os.environ.get("RUNTIME_LOCAL_PORTS", "").split(",") if p],
            "parking_arn": os.environ.get("PARKING_STATE_MACHINE_ARN", ""),
        }
        if cfg["parking_arn"]:
            if not ops.SFN_ARN_RE.match(cfg["parking_arn"]):
                raise ValueError("PARKING_STATE_MACHINE_ARN")
            _load_parking_config(cfg)
        for name in ("DOC_STATUS", "DOC_HOLD", "DOC_STOP"):
            if not os.environ[name]:
                raise ValueError(name)
        for key in ("instance_id", "token_param", "key_param", "host_alias", "region"):
            if not cfg[key]:
                raise ValueError(key)
        for port in cfg["ports"]:
            if not (port.isdigit() and 0 < int(port) < 65536):
                raise ValueError("RUNTIME_LOCAL_PORTS")
        return cfg
    except (KeyError, ValueError):
        return None


def _parse_body(event):
    raw = event.get("body") or ""
    if event.get("isBase64Encoded") and raw:
        try:
            data = base64.b64decode(raw, validate=True)
        except ValueError:
            raise Reply(400, {"status": "bad_request"})
    else:
        data = raw.encode("utf-8")
    if len(data) > MAX_BODY_BYTES:
        raise Reply(400, {"status": "bad_request"})
    if not data.strip():
        return {}
    try:
        parsed = json.loads(data)
    except ValueError:
        raise Reply(400, {"status": "bad_request"})
    if not isinstance(parsed, dict):
        raise Reply(400, {"status": "bad_request"})
    return parsed


def _secret(name, ctx):
    try:
        return auth.get_secret(name, ops.get_parameter)
    except (BotoCoreError, ClientError, KeyError) as error:
        ctx["extra"].append({"event": "aws_error", "code": _code(error)})
        return None


def _code(error):
    if isinstance(error, ClientError):
        return str(error.response.get("Error", {}).get("Code", "unknown"))[:64]
    return "error"


def _require_session(event, cfg, ctx):
    value = auth.parse_cookies(event).get(auth.COOKIE_NAME)
    if not value:
        raise Reply(401, {"status": "unauthorized"})
    key = _secret(cfg["key_param"], ctx)
    if not auth.secret_usable(key):
        if key is not None:
            ctx["extra"].append({"event": "misconfigured"})
        raise Reply(401, {"status": "unauthorized"})
    if not auth.verify_cookie(value, key, int(time.time()), cfg["session_days"]):
        raise Reply(401, {"status": "unauthorized"})


def _fail_login(ctx):
    auth.failed_login_delay()
    ctx["extra"].append({"event": "auth_failed"})
    raise Reply(401, {"status": "unauthorized"})


def _login(event, cfg, ctx):
    ctx["action"] = "login"
    body = _parse_body(event)
    token = _secret(cfg["token_param"], ctx)
    key = _secret(cfg["key_param"], ctx)
    if not (auth.secret_usable(token) and auth.secret_usable(key)):
        if token is not None and key is not None:
            ctx["extra"].append({"event": "misconfigured"})
        _fail_login(ctx)
    if not auth.check_token(body.get("token"), token):
        _fail_login(ctx)
    ctx["extra"].append({"event": "login_ok"})
    cookie = auth.issue_cookie(key, int(time.time()), cfg["session_days"])
    return 204, None, [cookie]


def _logout(ctx):
    ctx["action"] = "logout"
    return 204, None, [auth.expired_cookie()]


PHASES = {
    "pending": "starting",
    "stopping": "stopping",
    "shutting-down": "stopping",
    "stopped": "stopped",
}


def _phase(state, ping):
    if state == "running":
        return "runtime_starting" if ping == "Online" else "booting"
    return PHASES.get(state, "unknown")


def _status(cfg, ctx):
    ctx["action"] = "status"
    inst = ops.describe()
    ping = ops.ssm_ping() if inst["state"] == "running" else "unknown"
    uptime = inst["uptime_seconds"]
    if cfg["parking_arn"]:
        # Parked model: the data volumes only exist while the host is up, so the real cost is
        # instance + volumes per running hour; there is no always-on EBS monthly figure.
        volumes_hourly = round(cfg["ebs_gb"] * cfg["ebs_gb_month_usd"] / 730, 4)
        running_hourly = round(cfg["hourly_usd"] + volumes_hourly, 4)
        cost = {
            "model": "parked",
            "hourly_usd": cfg["hourly_usd"],
            "volumes_hourly_usd": volumes_hourly,
            "running_hourly_usd": running_hourly,
            "session_usd": round((uptime or 0) / 3600 * running_hourly, 4),
            "pin_daily_usd": round(running_hourly * 24, 2),
        }
    else:
        cost = {
            "model": "always_on",
            "hourly_usd": cfg["hourly_usd"],
            "session_usd": round((uptime or 0) / 3600 * cfg["hourly_usd"], 4),
            "ebs_monthly_usd_estimate": round(cfg["ebs_gb"] * cfg["ebs_gb_month_usd"], 2),
            "pin_daily_usd": round(cfg["hourly_usd"] * 24, 2),
        }
    body = {
        "instance": {
            "id": inst["id"],
            "state": inst["state"],
            "launch_time": inst["launch_time"],
            "uptime_seconds": uptime,
        },
        "ssm": {"ping": ping},
        "pinned": inst["pinned"],
        "phase": _phase(inst["state"], ping),
        "cost": cost,
        "limits": {
            "max_uptime_hours": cfg["max_uptime_hours"],
            "max_hold_hours": cfg["max_hold_hours"],
        },
        "server_now": int(time.time()),
    }
    if cfg["parking_arn"]:
        body["volume_parking"] = _parking_view(inst, ping, ctx)
    return 200, body, None


def _aws_failure(ctx, error):
    ctx["extra"].append({"event": "aws_error", "code": _code(error)})


def _parking_view(inst, ping, ctx):
    """The volume_parking block: phase view with ETA from history and live backup progress."""
    now = int(time.time())
    ds = parking.parse_data_state(inst.get("data_state_raw"))
    medians, live = {}, None
    start_medians = None
    if ds is not None and ds["phase"] not in ("parked", "failed"):
        stopping_side = inst["state"] in ("stopped", "stopping", "shutting-down") and not (
            ds["phase"].startswith("restore:") or ds["phase"] == "aborted")
        action = "park" if stopping_side else "restore"
        try:
            items = [parking.ddb_value({"M": item}) for item in ops.parking_history(action)]
            medians = parking.history_medians(items, action)
            if action == "restore":
                start_medians = medians
        except (BotoCoreError, ClientError) as error:
            _aws_failure(ctx, error)
        if ds["phase"] == "park:snapshotting" and ds["cycle"]:
            try:
                live = parking.snapshot_progress(ops.cycle_snapshots(ds["cycle"]))
            except (BotoCoreError, ClientError) as error:
                _aws_failure(ctx, error)
    if start_medians is None and inst["state"] in ("stopped", "stopping"):
        # The ETA of a start must be known before the click; ops.parking_history caches for 60 s.
        try:
            items = [parking.ddb_value({"M": item}) for item in ops.parking_history("restore")]
            start_medians = parking.history_medians(items, "restore")
        except (BotoCoreError, ClientError) as error:
            _aws_failure(ctx, error)
            start_medians = {}
    return parking.view(
        ec2_state=inst["state"], state_since=inst.get("state_since"), data_state=ds, ssm_ping=ping,
        now=now, medians=medians, live_progress=live, uptime_s=inst.get("uptime_seconds"),
        start_medians=start_medians,
    )


def _online(inst):
    return inst["state"] == "running" and ops.ssm_ping() == "Online"


def _host_body(parsed, pinned):
    host_now = parsed["now"]
    limits = parsed["limits"]
    state = parsed["state"]
    limit_seconds = limits["idle_limit_min"] * 60
    boot_time = parsed["boot_time"]
    idle_seconds = None
    updated_at = None
    reason = decision = None
    if state is not None:
        updated_at = state["updated_at"]
        if updated_at is None or updated_at < boot_time:
            # state.json from a previous boot (before the first watcher tick):
            # idle never predates this boot, mirroring the watcher baseline.
            idle_seconds = max(0, host_now - boot_time)
            updated_at = None
        else:
            if state["idle_seconds"] is not None:
                idle_seconds = state["idle_seconds"] + max(0, host_now - updated_at)
            pinned = pinned or state["pinned"] is True
            reason = state["reason"]
            decision = state["decision"]
    hold_until = parsed["hold_until"]
    remaining = None
    if not pinned and idle_seconds is not None:
        remaining = max(
            0,
            limit_seconds - idle_seconds,
            parsed["boot_time"] + limits["boot_grace_min"] * 60 - host_now,
            hold_until - host_now + limit_seconds if hold_until > host_now else 0,
        )
    max_uptime = None
    if limits["max_uptime_hours"] > 0 and not pinned:
        max_uptime = max(0, limits["max_uptime_hours"] * 3600 - (host_now - parsed["boot_time"]))
    candidates = [v for v in (remaining, max_uptime) if v is not None]
    return {
        "health": parsed["health"],
        "idle": {
            "seconds": idle_seconds,
            "limit_seconds": limit_seconds,
            "remaining_seconds": remaining,
            "reason": reason,
            "decision": decision,
            "updated_at": updated_at,
        },
        "hold_until": hold_until,
        "max_uptime_remaining_seconds": max_uptime,
        "shutdown_estimate_seconds": min(candidates) if candidates else None,
        "host_now": host_now,
    }


def _host(cfg, ctx):
    ctx["action"] = "host"
    inst = ops.describe()
    if not _online(inst):
        raise Reply(409, {"status": "host_unavailable"})
    now = ops.monotonic()
    if _host_cache["at"] is not None and now - _host_cache["at"] < HOST_CACHE_SECONDS:
        return 200, _host_cache["body"], None
    result = ops.wait_result(ops.send(os.environ["DOC_STATUS"]))
    if result is None:
        raise Reply(504, {"status": "probe_timeout"})
    status, code, stdout = result
    if code == 127:
        return 200, {"health": "update_pending"}, None
    parsed = ops.parse_status(stdout) if status == "Success" else None
    if parsed is None:
        raise Reply(502, {"status": "host_error"})
    body = _host_body(parsed, inst["pinned"])
    _host_cache["at"] = now
    _host_cache["body"] = body
    return 200, body, None


def _start(cfg, ctx, event):
    ctx["action"] = "start"
    body = _parse_body(event)
    fast = body.get("fast", False)
    if not set(body) <= {"fast"} or not isinstance(fast, bool) or (fast and not cfg["parking_arn"]):
        raise Reply(400, {"status": "bad_request"})
    ctx["fields"]["fast"] = fast
    inst = ops.describe()
    state = inst["state"]
    if cfg["parking_arn"]:
        # With volume parking every start goes through the restore state machine (#61).
        if state in ("pending", "running"):
            return 200, {"state": state}, None
        if state in ("stopped", "stopping"):
            restore = ops.start_restore(cfg["fast_rate"] if fast else 0)
            ctx["fields"]["restore"] = restore
            phase = (inst.get("data_state") or {}).get("phase") or ""
            if restore == "started" or not phase.startswith("restore:"):
                phase = "restore:requested"
            # An execution already in flight keeps its own rate: do not claim fast applied.
            return 202, {"state": state, "phase": phase, "restore": restore,
                         "fast": fast and restore == "started"}, None
        raise Reply(409, {"status": "unavailable"})
    if state == "stopped":
        ops.start_direct()
        return 202, {"state": "pending"}, None
    if state in ("pending", "running"):
        return 200, {"state": state}, None
    if state in ("stopping", "shutting-down"):
        raise Reply(409, {"status": "stopping"})
    raise Reply(409, {"status": "unavailable"})


def _epoch_of(value):
    if isinstance(value, datetime):
        if value.tzinfo is None:
            value = value.replace(tzinfo=timezone.utc)
        return int(value.timestamp())
    return parking.iso_to_epoch(value)


def _parking_info(cfg, ctx):
    ctx["action"] = "parking"
    inst = ops.describe()
    now = int(time.time())
    reads = {"attempted": 0, "failed": 0}

    def read(fetch):
        reads["attempted"] += 1
        try:
            return fetch()
        except (BotoCoreError, ClientError) as error:
            reads["failed"] += 1
            _aws_failure(ctx, error)
            return None

    state = read(lambda: parking.ddb_value({"M": ops.parking_state()})) or {}
    ids = parking.verified_snapshot_ids(state.get("last_verified_snapshots"))
    snapshots = None
    if ids:
        snapshots = read(lambda: ops.snapshots_by_id([snap_id for _, snap_id in ids]))
    schedule = None
    schedule_ok = False

    def fetch_schedule():
        nonlocal schedule, schedule_ok
        found = ops.get_schedule()
        schedule_ok = True
        if found is None:
            return None
        schedule = parking.parse_schedule(found, cfg["schedule_group"], cfg["parking_arn"])
        if schedule is None:
            ctx["fields"]["schedule"] = "foreign"
        return None

    read(fetch_schedule)
    restores = read(lambda: ops.parking_history("restore")) or []
    if reads["attempted"] and reads["failed"] == reads["attempted"]:
        raise Reply(502, {"status": "aws_error"})

    ds = parking.parse_data_state(inst.get("data_state_raw"))
    step = parking.view(ec2_state=inst["state"], state_since=inst.get("state_since"), data_state=ds,
                        ssm_ping="unknown", now=now, medians={}, live_progress=None,
                        uptime_s=inst.get("uptime_seconds"))["step"]

    by_id = {s.get("SnapshotId"): s for s in snapshots or [] if isinstance(s, dict)}
    picked = [(role, by_id[snap_id]) for role, snap_id in ids if snap_id in by_id]
    last_backup = None
    estimate = {"rate_mibps": cfg["fast_rate"], "snapshot_gib": None, "upper_bound": False,
                "usd_per_gib": cfg["init_usd_per_gib"], "estimated_usd": None}
    total_gib = None
    if picked:
        started = [e for e in (_epoch_of(s.get("StartTime")) for _, s in picked) if e is not None]
        last_backup = {"at": max(started) if started else None}
        for role in ("data", "root"):
            snap = next((s for r, s in picked if r == role), None)
            last_backup[role] = None if snap is None else {
                "snapshot_gib": parking.snapshot_gib(snap), "volume_gb": snap.get("VolumeSize")}
        estimate = parking.fast_start_estimate([s for _, s in picked], cfg["init_usd_per_gib"], cfg["fast_rate"])
        total_gib = estimate["snapshot_gib"]

    last_restore = next((parking.ddb_value({"M": i}) for i in restores[:1]), None) or {}
    used_fast = bool(last_restore.get("volume_initialization_rate_mibps"))
    fast_usd = estimate["estimated_usd"] if used_fast and inst["state"] == "running" else None
    cost = parking.cost_view(
        hourly_usd=cfg["hourly_usd"], ebs_gb=cfg["ebs_gb"], ebs_gb_month_usd=cfg["ebs_gb_month_usd"],
        uptime_s=inst.get("uptime_seconds"), last_started_at=parking.iso_to_epoch(state.get("last_started_at")),
        last_parked_at=parking.iso_to_epoch(state.get("last_parked_at")), now=now,
        snapshot_gib_total=total_gib, snapshot_gb_month_usd=cfg["snapshot_gb_month_usd"], fast_usd=fast_usd,
        snapshot_upper_bound=estimate["upper_bound"],
    )
    body = {
        "data_state": {"phase": ds["phase"] if ds else None, "label_key": step,
                       "updated": ds["updated"] if ds else None},
        "last_backup": last_backup,
        "cost": cost,
        "fast_start": estimate,
        "schedule": schedule,
        "schedule_limits": {"min_lead_s": parking.SCHEDULE_MIN_LEAD_S, "max_days": cfg["schedule_max_days"]},
        "ready_email": cfg["ready_email"],
    }
    if reads["failed"]:
        body["partial"] = True
    return 200, body, None


def _schedule_put(event, cfg, ctx):
    ctx["action"] = "schedule"
    body = _parse_body(event)
    try:
        spec = parking.validate_schedule(body, int(time.time()), cfg["schedule_max_days"])
    except parking.ScheduleError as error:
        ctx["fields"]["schedule"] = "invalid"
        raise Reply(400, {"status": "bad_request", "reason": error.reason})
    try:
        ops.create_schedule(
            spec["expression"], parking.schedule_description(spec["tz"], spec["fast"]),
            cfg["fast_rate"] if spec["fast"] else 0,
        )
    except ClientError as error:
        if _code(error) == "ConflictException":
            ctx["fields"]["schedule"] = "exists"
            raise Reply(409, {"status": "schedule_exists"})
        raise
    ctx["fields"]["schedule"] = "created"
    return 201, {"schedule": {"at": spec["at"], "tz": spec["tz"], "fast": spec["fast"]}}, None


def _schedule_delete(ctx):
    ctx["action"] = "schedule_delete"
    ctx["fields"]["schedule"] = "deleted" if ops.delete_schedule() else "none"
    return 200, {"schedule": None}, None


def _reconcile(event, cfg, ctx):
    ctx["action"] = "reconcile"
    if _parse_body(event):
        raise Reply(400, {"status": "bad_request"})
    inst = ops.describe()
    ds = parking.parse_data_state(inst.get("data_state_raw"))
    current = parking.view(ec2_state=inst["state"], state_since=inst.get("state_since"), data_state=ds,
                           ssm_ping="unknown", now=int(time.time()), medians={}, live_progress=None,
                           uptime_s=inst.get("uptime_seconds"))
    if inst["state"] == "pending" or not (current["step"] == "failed" or current["stale"]):
        raise Reply(409, {"status": "not_needed"})
    result = ops.start_reconcile()
    ctx["fields"]["reconcile"] = result
    return 202, {"reconcile": result}, None


def _stop(event, ctx):
    body = _parse_body(event)
    force = body.get("force", False)
    if not isinstance(force, bool):
        raise Reply(400, {"status": "bad_request"})
    ctx["action"] = "stop_force" if force else "stop"
    inst = ops.describe()
    state = inst["state"]
    if state in ("stopped", "stopping"):
        return 200, {"state": state}, None
    if force:
        if state not in ("running", "pending"):
            raise Reply(409, {"status": "unavailable"})
        ops.stop_force()
        return 202, {"mode": "force", "state": state}, None
    if not _online(inst):
        raise Reply(409, {"status": "ssm_offline", "hint": "force"})
    try:
        ops.send(os.environ["DOC_STOP"])
    except ClientError as error:
        if _code(error) == "InvalidInstanceId":
            raise Reply(409, {"status": "ssm_offline", "hint": "force"})
        raise
    return 202, {"mode": "graceful", "state": "running"}, None


def _hold(event, cfg, ctx):
    ctx["action"] = "hold"
    body = _parse_body(event)
    seconds = body.get("seconds")
    if (
        not isinstance(seconds, int)
        or isinstance(seconds, bool)
        or not 0 <= seconds <= cfg["max_hold_hours"] * 3600
    ):
        raise Reply(400, {"status": "bad_request"})
    ctx["fields"]["hold_seconds"] = seconds
    if not _online(ops.describe()):
        raise Reply(409, {"status": "host_unavailable"})
    result = ops.wait_result(ops.send(os.environ["DOC_HOLD"], {"seconds": [str(seconds)]}))
    _host_cache["at"] = None
    if result is None:
        raise Reply(504, {"status": "probe_timeout"})
    status, code, stdout = result
    if code == 127:
        raise Reply(409, {"status": "update_pending"})
    hold_until = ops.parse_hold(stdout) if status == "Success" else None
    if hold_until is None:
        raise Reply(502, {"status": "host_error"})
    return 200, {"hold_until": hold_until}, None


def _pin(event, ctx):
    ctx["action"] = "pin"
    pinned = _parse_body(event).get("pinned")
    if not isinstance(pinned, bool):
        raise Reply(400, {"status": "bad_request"})
    ctx["fields"]["pinned"] = pinned
    ops.set_pin(pinned)
    _host_cache["at"] = None
    return 200, {"pinned": pinned}, None


def _connect(cfg, ctx):
    ctx["action"] = "connect"
    target = f"aws ssm start-session --target {cfg['instance_id']} --region {cfg['region']}"
    forwards = [
        f"{target} --document-name AWS-StartPortForwardingSession "
        f"--parameters '{{\"portNumber\":[\"{p}\"],\"localPortNumber\":[\"{p}\"]}}'"
        for p in cfg["ports"]
    ]
    ssh = (
        f"Host {cfg['host_alias']}\n"
        "  User agent\n"
        "  ProxyCommand sh -c \"aws ssm start-session --target "
        f"{cfg['instance_id']} --document-name AWS-StartSSHSession "
        "--parameters 'portNumber=%p'\"\n"
    )
    return 200, {"ssm_session": target, "port_forward": forwards, "ssh_config": ssh}, None


def _api(event, method, path, ctx):
    if method not in API_METHODS[path]:
        raise Reply(405, {"status": "method_not_allowed"})
    cfg = load_config()
    if cfg is None:
        ctx["extra"].append({"event": "misconfigured"})
        raise Reply(500, {"status": "misconfigured"})
    if method in MUTATING and not auth.csrf_ok(event):
        raise Reply(403, {"status": "forbidden"})
    if path == "/api/session":
        if method == "POST":
            return _login(event, cfg, ctx)
        return _logout(ctx)
    _require_session(event, cfg, ctx)
    if path in PARKING_ROUTES and not cfg["parking_arn"]:
        raise Reply(409, {"status": "parking_disabled"})
    if path == "/api/status":
        return _status(cfg, ctx)
    if path == "/api/host":
        return _host(cfg, ctx)
    if path == "/api/start":
        return _start(cfg, ctx, event)
    if path == "/api/stop":
        return _stop(event, ctx)
    if path == "/api/hold":
        return _hold(event, cfg, ctx)
    if path == "/api/pin":
        return _pin(event, ctx)
    if path == "/api/connect":
        return _connect(cfg, ctx)
    if path == "/api/parking":
        return _parking_info(cfg, ctx)
    if path == "/api/schedule":
        if method == "PUT":
            return _schedule_put(event, cfg, ctx)
        return _schedule_delete(ctx)
    return _reconcile(event, cfg, ctx)


def handler(event, context):
    del context  # unused
    started = time.time()
    http = (event.get("requestContext") or {}).get("http") or {}
    method = str(http.get("method") or "").upper()
    path = event.get("rawPath") or http.get("path") or "/"
    ctx = {"action": "static", "extra": [], "fields": {}}
    response = None
    try:
        if path.startswith("/api/") and path in API_METHODS:
            status, body, cookies = _api(event, method, path, ctx)
            response = _json_response(status, body, cookies)
        elif path in _STATIC_FILES and path in STATIC:
            if method != "GET":
                raise Reply(405, {"status": "method_not_allowed"})
            response = _static_response(STATIC[path])
        else:
            raise Reply(404, {"status": "not_found"})
    except Reply as reply:
        response = _json_response(reply.status, reply.body, reply.cookies)
    except (BotoCoreError, ClientError) as error:
        ctx["extra"].append({"event": "aws_error", "code": _code(error)})
        response = _json_response(502, {"status": "aws_error"})
    except Exception:  # noqa: BLE001 - never leak exception text to the client
        ctx["extra"].append({"event": "aws_error", "code": "internal"})
        response = _json_response(500, {"status": "internal_error"})

    common = {
        "action": ctx["action"],
        "source_ip": http.get("sourceIp"),
        "request_id": (event.get("requestContext") or {}).get("requestId"),
        **ctx["fields"],
    }
    for extra in ctx["extra"]:
        log(**{**common, **extra, "result": "error" if extra["event"] != "login_ok" else "ok"})
    status_code = response["statusCode"]
    log(
        event="request",
        result="ok" if status_code < 400 else "error",
        http_status=status_code,
        duration_ms=int((time.time() - started) * 1000),
        **common,
    )
    return response
