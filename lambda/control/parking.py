"""Pure helpers of the volume parking UX (#62): DataState view, ETA, error text,
schedule validation and cost estimates. No AWS calls, no I/O."""

import math
import re
import statistics
from datetime import datetime, timezone
from decimal import Decimal

DATA_STATE_RE = re.compile(r"^v=1 [A-Za-z0-9 +\-=._:/@]{1,252}$")
CYCLE_RE = re.compile(r"^[prcs]-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{6}$")
ISO_Z_RE = re.compile(r"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,6})?Z$")
SNAP_RE = re.compile(r"^snap-[0-9a-f]{8,17}$")
TZ_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_+\-]{0,31}(/[A-Za-z0-9_+\-]{1,32}){0,2}$")
AT_EXPRESSION_RE = re.compile(r"^at\(([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})\)$")
DESCRIPTION_RE = re.compile(r"^agent-host one-shot start; tz=([^;]{1,64}); fast=([01])$")

PHASES = frozenset({
    "restore:waiting", "restore:creating", "restore:attaching", "restore:starting",
    "park:detaching", "park:snapshotting", "park:verifying",
    "seed:snapshotting", "seed:verifying", "reconcile:inspecting",
    "parked", "seeded", "started", "attached", "aborted", "failed",
})
TERMINAL_PHASES = frozenset({"parked", "seeded", "started", "attached", "aborted", "failed"})
ERROR_CODES = frozenset({
    "invalid_input", "disabled", "lock_timeout", "lock_lost", "instance_not_stopped",
    "instance_started", "unexpected_volumes", "missing_tags", "wrong_kms", "detach_timeout",
    "snapshot_error", "snapshot_timeout", "guard_rejected", "no_source_snapshot",
    "newer_unverified_snapshot", "ambiguous_volumes", "size_too_small", "create_failed",
    "available_timeout", "attach_timeout", "start_failed", "start_timeout", "aws_error",
    "internal", "delete_failed",
})

SCHEDULE_NAME = "start-once"          # IAM: schedule/<group>/start-*
SCHEDULE_MIN_LEAD_S = 120
HISTORY_LIMIT = 10
OK_OUTCOMES = {"restore": {"started"}, "park": {"parked"}}

DEFAULT_DURATIONS_S = {
    "restore:waiting": 0, "restore:creating": 30, "restore:attaching": 20,
    "restore:starting": 45, "host:waiting": 120,
    "ec2:stopping": 60, "park:pending": 30, "park:detaching": 40,
    "park:snapshotting": 900, "park:verifying": 20,
}
START_SEQUENCE = ["restore:waiting", "restore:creating", "restore:attaching",
                  "restore:starting", "host:waiting"]
STOP_SEQUENCE = ["ec2:stopping", "park:pending", "park:detaching",
                 "park:snapshotting", "park:verifying"]
STALE_AFTER_S = {"park:snapshotting": 600, "restore:waiting": 1500, "park:pending": 600}
STALE_DEFAULT_S = 900
POLL_FAST_S, POLL_BACKUP_S, POLL_STABLE_S = 5, 15, 30

SEED_EQUIVALENT = {"seed:snapshotting": "park:snapshotting", "seed:verifying": "park:verifying"}
EC2_STOPPING = ("stopping", "shutting-down")
GIB = 2 ** 30


class ScheduleError(Exception):
    """Invalid scheduled-start request; reason is a fixed short code."""

    def __init__(self, reason):
        super().__init__(reason)
        self.reason = reason


# --- numbers and dates ---------------------------------------------------------
def _is_number(value):
    if isinstance(value, bool) or not isinstance(value, (int, float, Decimal)):
        return False
    return math.isfinite(value)


def iso_to_epoch(value):
    """Epoch seconds from an ISO-8601 UTC string or a non-negative number, else None."""
    if isinstance(value, str):
        if not ISO_Z_RE.match(value):
            return None
        text = value[:-1]
        if "." in text:
            text = text.split(".", 1)[0]
        try:
            parsed = datetime.strptime(text, "%Y-%m-%dT%H:%M:%S")
        except ValueError:
            return None
        return int(parsed.replace(tzinfo=timezone.utc).timestamp())
    if _is_number(value) and value >= 0:
        return int(value)
    return None


def ddb_value(attr):
    """Minimal DynamoDB JSON deserializer. Unknown types give None."""
    if not isinstance(attr, dict) or len(attr) != 1:
        return None
    (kind, value), = attr.items()
    if kind == "S":
        return value if isinstance(value, str) else None
    if kind == "N":
        try:
            number = Decimal(value)
        except (ArithmeticError, TypeError, ValueError):
            return None
        if not number.is_finite():
            return None
        return int(number) if number == number.to_integral_value() else float(number)
    if kind == "BOOL":
        return value if isinstance(value, bool) else None
    if kind == "NULL":
        return None
    if kind == "M":
        if not isinstance(value, dict):
            return None
        return {key: ddb_value(item) for key, item in value.items()}
    if kind == "L":
        if not isinstance(value, list):
            return None
        return [ddb_value(item) for item in value]
    if kind == "SS":
        return list(value) if isinstance(value, list) else None
    if kind == "NS":
        if not isinstance(value, list):
            return None
        return [ddb_value({"N": item}) for item in value]
    return None


# --- DataState -----------------------------------------------------------------
def parse_data_state(value):
    """DataState v1 tag value to a dict, or None when absent, malformed or not v1."""
    if not isinstance(value, str) or not DATA_STATE_RE.match(value):
        return None
    fields = {}
    for part in value.split(" "):
        if "=" in part:
            key, item = part.split("=", 1)
            fields[key] = item
    if fields.get("v") != "1":
        return None
    phase = fields.get("phase")
    if phase not in PHASES:
        return None
    raw_progress = fields.get("progress", "")
    progress = None
    if raw_progress.isdigit() and len(raw_progress) <= 3 and int(raw_progress) <= 100:
        progress = int(raw_progress)
    cycle = fields.get("cycle")
    at = fields.get("at")
    err = fields.get("err")
    if err is not None and err not in ERROR_CODES:
        err = "unknown"
    return {
        "phase": phase,
        "progress": progress,
        "since": iso_to_epoch(fields.get("since")),
        "updated": iso_to_epoch(fields.get("updated")),
        "cycle": cycle if cycle is not None and CYCLE_RE.match(cycle) else None,
        "at": at if at in PHASES else None,
        "err": err,
    }


# --- history and ETA -----------------------------------------------------------
def history_medians(items, action):
    """{phase: (median_seconds, samples)} from successful history items."""
    ok = OK_OUTCOMES.get(action, set())
    values = {}
    taken = 0
    for item in items or []:
        if not isinstance(item, dict) or item.get("outcome") not in ok:
            continue
        if taken >= HISTORY_LIMIT:
            break
        taken += 1
        durations = item.get("phase_durations_s")
        if not isinstance(durations, dict):
            continue
        for phase, seconds in durations.items():
            if isinstance(phase, str) and _is_number(seconds) and 0 <= seconds <= 86400:
                values.setdefault(phase, []).append(seconds)
    return {phase: (int(round(statistics.median(samples))), len(samples)) for phase, samples in values.items()}


def expected(phase, medians):
    """(seconds, basis, samples) expected for one phase."""
    found = (medians or {}).get(phase)
    if found is not None:
        return found[0], "history", found[1]
    return DEFAULT_DURATIONS_S.get(phase, 0), "default", 0


def eta(sequence, current, elapsed_s, progress, medians):
    if current not in sequence:
        return {"eta_s": None, "eta_basis": "none", "eta_samples": 0, "overdue": False}
    elapsed = max(0, int(elapsed_s or 0))
    seconds, basis, samples = expected(current, medians)
    overdue = False
    if current == "park:snapshotting" and progress is not None and progress >= 10 and elapsed >= 60:
        remaining = elapsed * (100 - progress) / progress
        basis = "progress"
    else:
        remaining = seconds - elapsed
        if remaining < 0:
            overdue = True
            remaining = max(10, round(0.1 * seconds))
    total = remaining
    for phase in sequence[sequence.index(current) + 1:]:
        total += expected(phase, medians)[0]
    return {"eta_s": int(round(total)), "eta_basis": basis, "eta_samples": samples, "overdue": overdue}


# --- error text ------------------------------------------------------------------
ERROR_TEXT = {
    "snapshot_error": ("Respaldo falló, el disco sigue intacto",
                       "AWS marcó un snapshot con error. No se borró nada; reintenta el respaldo.",
                       ("reconcile",)),
    "snapshot_timeout": ("El respaldo tardó más de 8 horas",
                         "El disco sigue intacto. Reintenta el respaldo.", ("reconcile",)),
    "guard_rejected": ("La verificación de seguridad detuvo el borrado",
                       "El disco sigue intacto. Revisa la alerta por email antes de reintentar.",
                       ("reconcile",)),
    "delete_failed": ("El respaldo está verificado pero el disco no se pudo borrar",
                      "El disco sigue vivo (cuesta mientras exista). Reconcilia.", ("reconcile",)),
    "detach_timeout": ("No se pudo desconectar un disco a tiempo",
                       "Los discos siguen intactos. Reintenta.", ("reconcile",)),
    "instance_started": ("La instancia se encendió durante el respaldo",
                         "El respaldo se canceló; los discos siguen intactos.", ("reconcile",)),
    "instance_not_stopped": ("La instancia no terminó de apagarse",
                             "Nada cambió. Reintenta cuando esté apagada.", ("reconcile",)),
    "missing_tags": ("Faltan etiquetas en los discos",
                     "Etiqueta los volúmenes (procedimiento de semilla) y reconcilia.", ("reconcile",)),
    "unexpected_volumes": ("Hay un disco inesperado conectado",
                           "Requiere revisión manual de los volúmenes. Nada se borró.", ()),
    "wrong_kms": ("Un disco no usa la clave KMS del proyecto",
                  "Requiere revisión manual. Nada se borró.", ()),
    "lock_timeout": ("Otro ciclo tardó demasiado", "Se esperó 20 minutos. Reintenta.",
                     ("retry_start", "reconcile")),
    "lock_lost": ("El ciclo perdió el control",
                  "Otro proceso tomó el candado; nada se borró.", ("reconcile",)),
    "no_source_snapshot": ("No hay un respaldo verificado para restaurar",
                           "Requiere revisión manual (semilla).", ()),
    "newer_unverified_snapshot": ("Hay un respaldo más nuevo sin verificar",
                                  "No se restauró nada para no volver atrás. Requiere revisión manual.", ()),
    "ambiguous_volumes": ("Hay más de un disco candidato",
                          "Requiere revisión manual. Nada se borró.", ()),
    "size_too_small": ("El respaldo es más grande que el tamaño configurado",
                       "EBS no reduce discos: sube el tamaño en la configuración.", ()),
    "create_failed": ("No se pudo crear un disco desde el respaldo",
                      "Los respaldos no se tocaron. Reintenta el encendido.", ("retry_start",)),
    "available_timeout": ("El disco nuevo no quedó disponible a tiempo",
                          "Los respaldos no se tocaron. Reintenta el encendido.", ("retry_start",)),
    "attach_timeout": ("No se pudo conectar un disco a tiempo",
                       "Reintenta el encendido o reconcilia.", ("retry_start", "reconcile")),
    "start_failed": ("EC2 no pudo arrancar la instancia", "Reintenta el encendido.", ("retry_start",)),
    "start_timeout": ("La instancia no llegó a encenderse a tiempo",
                      "Reintenta el encendido o reconcilia.", ("retry_start", "reconcile")),
    "invalid_input": ("Solicitud rechazada por la Step Function",
                      "Error de integración; revisa los logs. Nada cambió.", ()),
    "disabled": ("Respaldo automático pausado",
                 "El interruptor de volume parking no está en enabled.", ()),
    "aws_error": ("Error de AWS durante el ciclo", "Reintenta en unos minutos.",
                  ("retry_start", "reconcile")),
    "internal": ("Error interno del ciclo", "Reconcilia; si se repite, revisa los logs.", ("reconcile",)),
    "unknown": ("Falló el ciclo de discos", "Revisa la alerta por email.", ("reconcile",)),
    "stale": ("Sin novedades del ciclo desde hace un rato",
              "Puede haber fallado o estar pausado. Puedes reconciliar.", ("reconcile",)),
}
INTACT_SUFFIX = " — tus discos siguen intactos"


def error_view(code, at, ec2_state):
    """Fixed Spanish text for one error code; never raw AWS text."""
    if code not in ERROR_TEXT:
        code = "unknown"
    title, detail, actions = ERROR_TEXT[code]
    if isinstance(at, str) and at.startswith(("park:", "seed:")) and "intacto" not in title:
        title += INTACT_SUFFIX
    allowed = []
    for action in actions:
        if action == "retry_start" and ec2_state != "stopped":
            continue
        if action == "reconcile" and ec2_state == "pending":
            continue
        allowed.append(action)
    return {"code": code, "at": at if at in PHASES else None, "title": title, "detail": detail,
            "actions": allowed}


# --- the view ----------------------------------------------------------------------
def _view_base():
    return {"phase": None, "progress": None, "flow": "legacy", "step": "legacy", "since": None,
            "updated": None, "cycle": None, "eta_s": None, "eta_basis": "none", "eta_samples": 0,
            "overdue": False, "stale": False, "can_start": False, "start_preempts_park": False,
            "error": None, "poll_after_s": POLL_FAST_S, "start_eta": None}


def _start_eta(medians):
    """ETA of a full start from the parked state, available before the click.

    restore:waiting only has history when a start waited for the lock, so the basis is
    "history" as soon as any phase of the sequence has samples."""
    total = 0
    samples = 0
    for phase in START_SEQUENCE:
        seconds, basis, count = expected(phase, medians)
        total += seconds
        if basis == "history":
            samples = max(samples, count)
    return {"eta_s": int(round(total)), "eta_basis": "history" if samples else "default", "eta_samples": samples}


def _row(ec2_state, phase):
    """(step, flow, eta_sequence, eta_phase, poll) for one EC2 state and DataState phase."""
    if phase == "failed":
        return "failed", "failed", None, None, POLL_STABLE_S
    if ec2_state in ("stopped", "stopping") and phase in ("restore:waiting", "restore:creating", "aborted"):
        return "restoring", "start", START_SEQUENCE, "restore:waiting" if phase == "aborted" else phase, POLL_FAST_S
    if ec2_state == "stopped" and phase == "restore:attaching":
        return "attaching", "start", START_SEQUENCE, "restore:attaching", POLL_FAST_S
    if ec2_state in ("stopped", "pending", "running") and phase == "restore:starting":
        return "booting", "start", START_SEQUENCE, "restore:starting", POLL_FAST_S
    if ec2_state == "pending":
        return "booting", "start", START_SEQUENCE, "restore:starting", POLL_FAST_S
    if ec2_state == "running":
        return "waiting_host", "start", START_SEQUENCE, "host:waiting", POLL_FAST_S
    if ec2_state in EC2_STOPPING:
        return "stopping", "stop", STOP_SEQUENCE, "ec2:stopping", POLL_FAST_S
    if ec2_state == "stopped":
        if phase in ("started", "attached", "seeded"):
            return "stopping", "stop", STOP_SEQUENCE, "park:pending", POLL_FAST_S
        if phase == "park:detaching":
            return "stopping", "stop", STOP_SEQUENCE, "park:detaching", POLL_FAST_S
        if phase in ("park:snapshotting", "park:verifying", "seed:snapshotting", "seed:verifying"):
            return "backing_up", "stop", STOP_SEQUENCE, SEED_EQUIVALENT.get(phase, phase), POLL_BACKUP_S
        if phase == "reconcile:inspecting":
            return "reconciling", "idle", None, None, POLL_FAST_S
        if phase == "parked":
            return "parked", "idle", None, None, POLL_STABLE_S
    return None


def view(*, ec2_state, state_since, data_state, ssm_ping, now, medians, live_progress, uptime_s=None,
         start_medians=None):
    """The `volume_parking` block of /api/status (see the plan, section 4.1)."""
    del ssm_ping  # reserved: readiness is decided by the client with /api/host
    out = _view_base()
    if data_state is None:
        out["can_start"] = ec2_state in ("stopped", "stopping")
        if out["can_start"]:
            out["start_eta"] = _start_eta(start_medians)
        return out
    phase = data_state["phase"]
    row = _row(ec2_state, phase)
    out.update({"phase": phase, "progress": data_state["progress"], "since": data_state["since"],
                "updated": data_state["updated"], "cycle": data_state["cycle"]})
    if row is None:
        return out
    step, flow, sequence, eta_phase, poll = row
    out.update({"step": step, "flow": flow, "poll_after_s": poll})

    if step == "backing_up":
        out["progress"] = 100 if phase in ("park:verifying", "seed:verifying") else max(
            live_progress or 0, data_state["progress"] or 0)

    since = data_state["since"]
    if step == "waiting_host":
        elapsed = uptime_s or 0
    elif eta_phase in ("ec2:stopping", "park:pending"):
        elapsed = now - state_since if state_since else 0
    elif step == "booting" and phase != "restore:starting":
        elapsed = now - state_since if state_since else 0
    else:
        elapsed = now - since if since else 0
    if sequence is not None:
        out.update(eta(sequence, eta_phase, max(0, elapsed), out["progress"], medians))

    # Stale: a non-terminal phase without news, or a stop that never reached the cycle.
    ref = None
    if eta_phase == "park:pending":
        ref = state_since
        stale_key = "park:pending"
    elif phase not in TERMINAL_PHASES:
        ref = data_state["updated"] or since
        stale_key = phase
    if ref and now - ref > STALE_AFTER_S.get(stale_key, STALE_DEFAULT_S):
        out["stale"] = True
        out["error"] = error_view("stale", phase, ec2_state)
    if step == "failed":
        out["error"] = error_view(data_state["err"] or "unknown", data_state["at"], ec2_state)

    out["can_start"] = ec2_state in ("stopped", "stopping") and step not in ("restoring", "attaching", "booting")
    out["start_preempts_park"] = step in ("stopping", "backing_up")
    if out["can_start"]:
        out["start_eta"] = _start_eta(start_medians)
    return out


def snapshot_progress(snapshots):
    """Average snapshot Progress weighted by VolumeSize, or None without usable entries."""
    total = 0
    done = 0
    for snapshot in snapshots or []:
        if not isinstance(snapshot, dict):
            continue
        size = snapshot.get("VolumeSize")
        raw = str(snapshot.get("Progress", "")).rstrip("%")
        if not _is_number(size) or size <= 0 or not raw.isdigit() or len(raw) > 3:
            continue
        total += size
        done += min(100, int(raw)) * size
    if total <= 0:
        return None
    return min(100, int(done / total + 0.5))


# --- schedule ----------------------------------------------------------------------
def validate_schedule(body, now, max_days):
    keys = set(body) if isinstance(body, dict) else set()
    if not isinstance(body, dict) or not keys <= {"at", "tz", "fast"} or not {"at", "tz"} <= keys:
        raise ScheduleError("keys")
    at = body["at"]
    if not isinstance(at, int) or isinstance(at, bool):
        raise ScheduleError("at_type")
    at -= at % 60
    if at < now + SCHEDULE_MIN_LEAD_S:
        raise ScheduleError("at_past")
    if at > now + max_days * 86400:
        raise ScheduleError("at_too_far")
    tz = body["tz"]
    if not isinstance(tz, str) or len(tz) > 64 or not TZ_RE.fullmatch(tz) or ".." in tz:
        raise ScheduleError("tz")
    fast = body.get("fast", False)
    if not isinstance(fast, bool):
        raise ScheduleError("fast")
    stamp = datetime.fromtimestamp(at, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%S")
    return {"at": at, "tz": tz, "fast": fast, "expression": "at(%s)" % stamp}


def schedule_description(tz, fast):
    return "agent-host one-shot start; tz=%s; fast=%d" % (tz, 1 if fast else 0)


def parse_schedule(resp, expected_group, expected_target_arn):
    """{"at", "tz", "fast"} of our own one-shot schedule, or None when it is not ours."""
    if not isinstance(resp, dict):
        return None
    if resp.get("GroupName") != expected_group or resp.get("ScheduleExpressionTimezone") != "UTC":
        return None
    match = AT_EXPRESSION_RE.match(str(resp.get("ScheduleExpression", "")))
    if not match:
        return None
    target = resp.get("Target")
    if not isinstance(target, dict) or target.get("Arn") != expected_target_arn:
        return None
    try:
        parsed = datetime.strptime(match.group(1), "%Y-%m-%dT%H:%M:%S")
    except ValueError:
        return None
    tz, fast = "UTC", False
    described = DESCRIPTION_RE.match(str(resp.get("Description", "")))
    if described:
        fast = described.group(2) == "1"
        if len(described.group(1)) <= 64 and TZ_RE.fullmatch(described.group(1)) and ".." not in described.group(1):
            tz = described.group(1)
    return {"at": int(parsed.replace(tzinfo=timezone.utc).timestamp()), "tz": tz, "fast": fast}


# --- snapshots and costs -------------------------------------------------------------
def snapshot_gib(snapshot):
    """Data size of one snapshot in GiB (1 decimal), or None when AWS did not report it."""
    size = snapshot.get("FullSnapshotSizeInBytes") if isinstance(snapshot, dict) else None
    if not _is_number(size) or size < 0:
        return None
    return round(size / GIB, 1)


def fast_start_estimate(snapshots, usd_per_gib, rate_mibps=None):
    """GiB to initialize and their estimated cost (None without a configured price)."""
    gib = 0.0
    upper_bound = False
    for snapshot in snapshots or []:
        size = snapshot.get("FullSnapshotSizeInBytes") if isinstance(snapshot, dict) else None
        if _is_number(size) and size >= 0:
            gib += size / GIB
            continue
        volume = snapshot.get("VolumeSize") if isinstance(snapshot, dict) else None
        if _is_number(volume) and volume >= 0:
            gib += volume
            upper_bound = True
    estimated = round(gib * usd_per_gib, 2) if usd_per_gib is not None else None
    return {"rate_mibps": rate_mibps, "snapshot_gib": round(gib, 1), "upper_bound": upper_bound,
            "usd_per_gib": usd_per_gib, "estimated_usd": estimated}


def _usd(value):
    return None if value is None else round(value, 2)


def cost_view(*, hourly_usd, ebs_gb, ebs_gb_month_usd, uptime_s, last_started_at, last_parked_at,
              now, snapshot_gib_total, snapshot_gb_month_usd, fast_usd, snapshot_upper_bound=False):
    volume_hourly = ebs_gb * ebs_gb_month_usd / 730
    compute = volumes = None
    if uptime_s is not None:
        compute = hourly_usd * uptime_s / 3600
        if last_started_at is not None and now >= last_started_at:
            volumes = volume_hourly * (now - last_started_at) / 3600
    parts = [part for part in (compute, volumes, fast_usd) if part is not None]
    last_cycle = None
    if last_started_at is not None and last_parked_at is not None and last_parked_at > last_started_at:
        hours = (last_parked_at - last_started_at) / 3600
        last_cycle = {"hours": round(hours, 1), "total_usd": _usd((hourly_usd + volume_hourly) * hours)}
    parked = None if snapshot_gib_total is None else _usd(snapshot_gib_total * snapshot_gb_month_usd)
    return {
        "session": {"compute_usd": _usd(compute), "volumes_usd": _usd(volumes),
                    "fast_start_usd": _usd(fast_usd), "total_usd": _usd(sum(parts)) if parts else None},
        "last_cycle": last_cycle,
        "parked_monthly_usd_estimate": parked,
        "parked_monthly_upper_bound": bool(snapshot_upper_bound),
    }


def verified_snapshot_ids(value):
    """[(role, snapshot id)] from `last_verified_snapshots`, keeping only valid ids (max 2)."""
    found = []
    if isinstance(value, dict):
        entries = list(value.items())
    elif isinstance(value, str):
        entries = [("data", value)]
    else:
        return found
    for role, item in entries:
        if isinstance(item, dict):
            item = item.get("snapshot_id") or item.get("SnapshotId")
        if isinstance(item, str) and SNAP_RE.match(item) and role in ("root", "data"):
            found.append((role, item))
    return found[:2]
