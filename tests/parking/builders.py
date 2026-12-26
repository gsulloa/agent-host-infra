"""Plain-dict builders shared by the parking tests (fake ids only)."""
import os
import sys
from datetime import datetime, timedelta, timezone

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "lambda", "parking"))

import parking_core as core  # noqa: E402

INSTANCE = "i-0123456789abcdef0"
KMS = "arn:aws:kms:us-east-1:123456789012:key/11111111-2222-3333-4444-555555555555"
OTHER_KMS = "arn:aws:kms:us-east-1:123456789012:key/99999999-2222-3333-4444-555555555555"
T0 = datetime(2026, 12, 26, 10, 0, 0, tzinfo=timezone.utc)
CONFIG = {
    "instance_id": INSTANCE, "project": "agent-host", "kms_key_arn": KMS,
    "availability_zone": "us-east-1a", "root_device": "/dev/sda1", "data_device": "/dev/sdg",
    "root_volume_name": "agent-host-root", "data_volume_name": "agent-host-data",
}
DEVICES = {"root": "/dev/sda1", "data": "/dev/sdg"}


def tagset(**kw):
    return [{"Key": k, "Value": v} for k, v in kw.items()]


def role_tags(role, **extra):
    base = {"Project": "agent-host", "AgentHostInstance": INSTANCE, "AgentHostRole": role}
    base.update(extra)
    return tagset(**base)


def volume(role, vid=None, *, attached=True, size=None, state=None, kms=KMS, encrypted=True, tags=None):
    vid = vid or "vol-%s000000000001" % role
    atts = [{"InstanceId": INSTANCE, "Device": DEVICES[role], "State": "attached", "VolumeId": vid}] if attached else []
    return {"VolumeId": vid, "Size": size or (30 if role == "root" else 100),
            "State": state or ("in-use" if attached else "available"), "Attachments": atts,
            "Encrypted": encrypted, "KmsKeyId": kms,
            "Tags": role_tags(role) if tags is None else tags}


def instance(state="stopped", launch=None, mappings=None):
    return {"InstanceId": INSTANCE, "State": {"Name": state},
            "LaunchTime": launch or (T0 - timedelta(hours=1)),
            "RootDeviceName": "/dev/sda1", "BlockDeviceMappings": mappings or []}


def snapshot(role, sid=None, *, vid=None, start=None, state="completed", progress="100%", size=None,
             kms=KMS, encrypted=True, verified=None, cycle="p-test", tags=None):
    extra = {"ManagedBy": "agent-host-parking", "AgentHostParking": "cycle", "AgentHostCycle": cycle}
    if verified:
        extra["AgentHostVerified"] = verified
    return {"SnapshotId": sid or f"snap-{role}0000000001", "VolumeId": vid or "vol-%s000000000001" % role,
            "State": state, "Progress": progress, "StartTime": start or (T0 + timedelta(minutes=5)),
            "VolumeSize": size or (30 if role == "root" else 100), "Encrypted": encrypted, "KmsKeyId": kms,
            "Tags": role_tags(role, **extra) if tags is None else tags}


def classified(instance_, volumes):
    return core.classify_attachments(instance_, volumes, CONFIG)
