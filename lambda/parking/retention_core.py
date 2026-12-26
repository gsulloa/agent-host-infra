"""Pure snapshot retention for volume parking (#63). No AWS calls, no boto3.

plan_retention decides which verified cycle snapshots may be deleted. It only
ever proposes snapshots that are completed, verified, not held, strictly older
than the newest verified snapshot of their role and not protected; anything
else is kept or skipped. The invariants at the end of the planning raise
RetentionInvariantError instead of returning a plan that would break them.
"""
from datetime import timedelta, timezone

import parking_core as core

ROLES = core.ROLES
MIN_AGE_S = 3600
HOLD_TAG = "AgentHostRetain"
HUGE_GB = 10 ** 9


class RetentionInvariantError(Exception):
    """A plan would delete a snapshot that must be kept. Never caught by the handler."""


def tags_of(snapshot):
    return core.tags_of(snapshot)


def start_time(snapshot):
    """StartTime as an aware UTC datetime (boto3 datetime or ISO text); None when unusable."""
    try:
        value = core.parse_time(snapshot.get("StartTime"))
    except (ValueError, TypeError, AttributeError):
        return None
    return value.astimezone(timezone.utc) if value is not None else None


def is_cycle_snapshot(snapshot, *, role, instance_id, project):
    tags = tags_of(snapshot)
    return (tags.get(core.TAG_PROJECT) == project
            and tags.get(core.TAG_MANAGED_BY) == core.MANAGED_BY
            and tags.get(core.TAG_PARKING) == core.PARKING_VALUE
            and tags.get(core.TAG_INSTANCE) == instance_id
            and tags.get(core.TAG_ROLE) == role)


def is_verified(snapshot):
    return bool(tags_of(snapshot).get(core.TAG_VERIFIED))


def is_held(snapshot):
    return HOLD_TAG in tags_of(snapshot)


def _select_deletes(verified, keep, newest_start, now, min_age_s):
    """Verified snapshots (newest first) that are not kept and strictly older than the newest."""
    out = []
    for snap in verified:
        sid = snap["SnapshotId"]
        if sid in keep:
            continue
        started = start_time(snap)
        if started < newest_start:
            if (now - started).total_seconds() >= min_age_s:
                out.append(sid)
            else:
                keep.setdefault(sid, []).append("too_recent")
        else:
            keep.setdefault(sid, []).append("tie")
    return out


def _plan_role(role, snapshots, *, instance_id, project, kms_key_arn, now, keep_last, keep_daily_days,
               protected_ids, protected_cycles, min_age_s):
    cyc = [s for s in snapshots if is_cycle_snapshot(s, role=role, instance_id=instance_id, project=project)]
    keep, skip = {}, {}
    verified = []
    for snap in cyc:
        sid = snap["SnapshotId"]
        if snap.get("State") != "completed":
            skip[sid] = "not_completed"
        elif not is_verified(snap):
            skip[sid] = "unverified"
        elif is_held(snap):
            skip[sid] = "held"
        elif start_time(snap) is None:
            skip[sid] = "bad_start_time"
        else:
            verified.append(snap)
    result = {"keep": keep, "skip": skip, "delete": [], "frozen": None}
    if not verified:
        return result
    verified.sort(key=lambda s: (start_time(s), s["SnapshotId"]), reverse=True)
    newest = verified[0]

    def mark(sid, reason):
        keep.setdefault(sid, [])
        if reason not in keep[sid]:
            keep[sid].append(reason)

    parseable = [s for s in cyc if start_time(s) is not None]
    chosen_id = None
    try:
        chosen_id = core.select_snapshot(parseable, role=role, instance_id=instance_id, project=project,
                                         kms_key_arn=kms_key_arn, max_size_gb=HUGE_GB)["SnapshotId"]
    except core.ParkingError as exc:
        if exc.code != "no_source_snapshot":
            result["frozen"] = exc.code
    except (KeyError, ValueError, TypeError):
        result["frozen"] = "invalid_snapshot"
    if result["frozen"]:
        for snap in verified:
            mark(snap["SnapshotId"], "frozen")
        return result
    if chosen_id:
        mark(chosen_id, "restore_source")
    mark(newest["SnapshotId"], "latest_verified")
    for snap in verified[:keep_last]:
        mark(snap["SnapshotId"], "last_n")
    for offset in range(keep_daily_days):
        day = (now - timedelta(days=offset)).astimezone(timezone.utc).date()
        for snap in verified:
            if start_time(snap).date() == day:
                mark(snap["SnapshotId"], "daily")
                break
    for snap in verified:
        sid = snap["SnapshotId"]
        if sid in protected_ids:
            mark(sid, "protected_id")
        if tags_of(snap).get(core.TAG_CYCLE) in protected_cycles:
            mark(sid, "protected_cycle")
    newest_start = start_time(newest)
    result["delete"] = _select_deletes(verified, keep, newest_start, now, min_age_s)
    _check_invariants(result, verified, newest, chosen_id, newest_start)
    return result


def _check_invariants(result, verified, newest, chosen_id, newest_start):
    delete = result["delete"]
    if not delete:
        return
    by_id = {s["SnapshotId"]: s for s in verified}
    if newest["SnapshotId"] in delete:
        raise RetentionInvariantError("the latest verified snapshot is in the delete list")
    if chosen_id in delete:
        raise RetentionInvariantError("the restore source is in the delete list")
    newest_delete = max(start_time(by_id[sid]) for sid in delete if sid in by_id)
    if not any(start_time(by_id[sid]) > newest_delete for sid in result["keep"] if sid in by_id):
        raise RetentionInvariantError("no kept verified snapshot is newer than the deleted ones")
    for sid in delete:
        snap = by_id.get(sid)
        if (snap is None or snap.get("State") != "completed" or not is_verified(snap) or is_held(snap)
                or sid in result["keep"] or start_time(snap) >= newest_start):
            raise RetentionInvariantError(f"{sid} must not be deleted")


def plan_retention(snapshots, *, instance_id, project, kms_key_arn, now, keep_last, keep_daily_days,
                   protected_ids, protected_cycles, max_deletes, min_age_s=MIN_AGE_S):
    """{"roles": {role: {"keep": {id: [reasons]}, "skip": {id: reason}, "delete": [id], "frozen": code|None}},
        "deletes": [(role, id)], "deferred": int}"""
    now = core.parse_time(now)
    protected_ids, protected_cycles = set(protected_ids or ()), set(protected_cycles or ())
    roles, candidates = {}, []
    for role in ROLES:
        roles[role] = _plan_role(role, snapshots, instance_id=instance_id, project=project,
                                 kms_key_arn=kms_key_arn, now=now, keep_last=keep_last,
                                 keep_daily_days=keep_daily_days, protected_ids=protected_ids,
                                 protected_cycles=protected_cycles, min_age_s=min_age_s)
        by_id = {s["SnapshotId"]: s for s in snapshots}
        candidates += [(start_time(by_id[sid]), sid, role) for sid in roles[role]["delete"]]
    candidates.sort()
    ordered = [(role, sid) for _, sid, role in candidates]
    return {"roles": roles, "deletes": ordered[:max_deletes], "deferred": max(0, len(ordered) - max_deletes)}
