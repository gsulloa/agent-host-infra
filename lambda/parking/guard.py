"""The only code allowed to delete a volume.

A volume is deleted only after evaluate_guard approves twice (with the lock
taken conditionally in between), always rereading AWS and DynamoDB: the event
carries just the cycle id and the role, never a volume or snapshot id.
"""
import json

import awsio
import parking_core as core
from awsio import ConditionFailed, call, get_item, plain
from parking_core import GuardRejected, ParkingError

_KEYS = {"op", "cycle_id", "role", "execution_id"}


def _log(**fields):
    print(json.dumps({"op": "guard", **fields}, default=str, sort_keys=True))


def _read(ec2, instance_id, volume_id, snapshot_id):
    """Fresh view of the volume (None when gone), the snapshot and the instance."""
    try:
        volumes = call(ec2.describe_volumes, VolumeIds=[volume_id])["Volumes"]
    except awsio.AwsCodeError as exc:
        if exc.aws_code != "InvalidVolume.NotFound":
            raise
        volumes = []
    volume = volumes[0] if volumes and volumes[0].get("State") not in ("deleting", "deleted") else None
    snapshot = call(ec2.describe_snapshots, SnapshotIds=[snapshot_id], OwnerIds=["self"])["Snapshots"][0]
    instance = call(ec2.describe_instances, InstanceIds=[instance_id])["Reservations"][0]["Instances"][0]
    return volume, snapshot, instance


def _delete_verified_volume(event, cfg):
    ec2 = awsio.ec2()
    ddb = awsio.table()
    op, cycle_id, role, execution_id = event["op"], event["cycle_id"], event["role"], event["execution_id"]
    cycle = get_item({"pk": f"cycle#{cycle_id}", "sk": "meta"})
    lock = get_item(awsio.LOCK_KEY)
    if cycle is None or lock is None:
        raise GuardRejected("cycle_or_lock_missing")
    entry = next((s for s in cycle.get("snapshots") or [] if s.get("role") == role), None)
    if entry is None:
        raise GuardRejected("snapshot_not_recorded")
    volume_id, snapshot_id = entry["volume_id"], entry["snapshot_id"]
    volume, snapshot, instance = _read(ec2, cfg["instance_id"], volume_id, snapshot_id)
    if volume is None:
        marked = (cycle.get("deleting") or {}).get(role)
        verified = core.tags_of(snapshot).get(core.TAG_VERIFIED) == cycle_id
        if op == "verify_and_delete" and marked and verified and snapshot["SnapshotId"] == snapshot_id:
            _log(role=role, volume_id=volume_id, snapshot_id=snapshot_id, deleted=True, idempotent=True)
            return {"deleted": True, "idempotent": True, "volume_id": volume_id, "snapshot_id": snapshot_id}
        raise GuardRejected("volume_missing")
    now = awsio.now()
    args = dict(role=role, cycle_id=cycle_id, execution_id=execution_id, op=op, config=cfg)
    failures = core.evaluate_guard(volume=volume, snapshot=snapshot, instance=instance, cycle=cycle, lock=lock,
                                   now=now, **args)
    if failures:
        _log(role=role, volume_id=volume_id, snapshot_id=snapshot_id, failures=failures, deleted=False)
        raise GuardRejected(*failures)
    call(ec2.create_tags, Resources=[snapshot_id], Tags=[{"Key": core.TAG_VERIFIED, "Value": cycle_id}])
    if op == "verify_only":
        verified_map = dict((get_item({"pk": "state", "sk": "current"}) or {}).get("last_verified_snapshots") or {})
        verified_map[role] = snapshot_id
        call(ddb.update_item, Key={"pk": "state", "sk": "current"}, UpdateExpression="SET #s0 = :s0",
             ExpressionAttributeNames={"#s0": "last_verified_snapshots"},
             ExpressionAttributeValues={":s0": verified_map})
        _log(role=role, volume_id=volume_id, snapshot_id=snapshot_id, verified=True, deleted=False)
        return {"deleted": False, "verified": True, "volume_id": volume_id, "snapshot_id": snapshot_id}
    try:
        call(ddb.update_item, Key=awsio.LOCK_KEY, UpdateExpression="SET #phase = :deleting",
             ConditionExpression=core.COND_LOCK_DELETE,
             ExpressionAttributeNames={"#owner": "owner", "#phase": "phase", "#preempt": "preempt_requested"},
             ExpressionAttributeValues={":me": execution_id, ":deleting": core.PHASE_VERIFYING, ":false": False})
    except ConditionFailed:
        raise GuardRejected("preempted") from None
    call(ddb.update_item, Key={"pk": f"cycle#{cycle_id}", "sk": "meta"}, UpdateExpression="SET deleting.#role = :t",
         ExpressionAttributeNames={"#role": role}, ExpressionAttributeValues={":t": True})
    volume, snapshot, instance = _read(ec2, cfg["instance_id"], volume_id, snapshot_id)
    if volume is None:
        raise GuardRejected("volume_missing")
    failures = core.evaluate_guard(volume=volume, snapshot=snapshot, instance=instance, cycle=cycle, lock=lock,
                                   now=awsio.now(), **args)
    if failures:
        _log(role=role, volume_id=volume_id, snapshot_id=snapshot_id, failures=failures, deleted=False)
        raise GuardRejected(*failures)
    try:
        ec2.delete_volume(VolumeId=volume_id)
    except Exception as exc:  # the volume may be alive: report it
        code = getattr(exc, "response", {}).get("Error", {}).get("Code", "Unknown")
        if code in core.TRANSIENT_CODES:
            # Safe to retry: the next run rereads everything, or finds the volume gone and marked.
            raise core.TransientAwsError(code) from None
        raise ParkingError("delete_failed", f"{volume_id}: {code}") from None
    _log(role=role, volume_id=volume_id, snapshot_id=snapshot_id, deleted=True)
    return {"deleted": True, "volume_id": volume_id, "snapshot_id": snapshot_id}


def handler(event, context=None):
    if (not isinstance(event, dict) or set(event) != _KEYS
            or event["op"] not in ("verify_and_delete", "verify_only") or event["role"] not in core.ROLES
            or not isinstance(event["cycle_id"], str) or not isinstance(event["execution_id"], str)):
        raise GuardRejected("invalid_input")
    try:
        return _delete_verified_volume(event, awsio.config())
    except awsio.AwsCodeError as exc:
        raise ParkingError("aws_error", exc.aws_code) from None
