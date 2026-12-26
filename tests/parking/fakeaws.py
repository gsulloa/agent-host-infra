"""In-memory AWS for the parking tests: no boto3, no network, no credentials.

FakeWorld models the host instance, its EBS volumes, snapshots, the DynamoDB
table, SSM, Step Functions executions and SNS, with a fake clock, a journal of
every call, failure injection and the data-loss invariants (I1-I5).
"""
import copy
import io
import os
import re
import sys
import types
from datetime import timedelta
from decimal import Decimal
from unittest import mock

from tests.parking.builders import CONFIG, INSTANCE, KMS, T0, role_tags

MUTATING = ("create_volume", "delete_volume", "attach_volume", "detach_volume", "create_snapshot",
            "start_instances", "delete_snapshot")
# What the retention role's IAM policy requires of a snapshot (iam_retention.tf, checked by a bats test):
# these tags equal these values, AgentHostVerified exists and AgentHostRetain does not.
RETENTION_IAM_EQUALS = {"Project": "agent-host", "ManagedBy": "agent-host-parking", "AgentHostParking": "cycle",
                        "AgentHostInstance": INSTANCE, "AgentHostRole": ("root", "data")}
RETENTION_IAM_TAGS = tuple(RETENTION_IAM_EQUALS) + ("AgentHostVerified", "AgentHostRetain")
SNAPSHOT_SECONDS = 150
VOLUME_CREATE_SECONDS = 12
DETACH_SECONDS = 8
START_SECONDS = 20
STOP_SECONDS = 10


class ClientError(Exception):
    """Same shape as botocore.exceptions.ClientError."""

    def __init__(self, error_response, operation_name):
        self.response = error_response
        self.operation_name = operation_name
        super().__init__(f"{error_response['Error']['Code']} on {operation_name}")


def err(code, operation="op", message=""):
    return ClientError({"Error": {"Code": code, "Message": message or code}}, operation)


_STATE = {"world": None}


def _install_modules():
    boto3 = types.ModuleType("boto3")
    boto3.client = lambda name, *a, **k: _STATE["world"].client(name)
    boto3.resource = lambda name, *a, **k: types.SimpleNamespace(Table=lambda table: _STATE["world"].table)
    botocore = types.ModuleType("botocore")
    exceptions = types.ModuleType("botocore.exceptions")
    exceptions.ClientError = ClientError
    botocore.exceptions = exceptions
    sys.modules.update({"boto3": boto3, "botocore": botocore, "botocore.exceptions": exceptions})


_install_modules()

import awsio  # noqa: E402  (needs the fake boto3 and builders' sys.path entry)
import parking_core as core  # noqa: E402


def _freeze(value):
    """Mimic the boto3 resource: ints become Decimal, floats are rejected."""
    if isinstance(value, bool) or value is None or isinstance(value, str):
        return value
    if isinstance(value, float):
        raise TypeError("Float types are not supported. Use Decimal types instead.")
    if isinstance(value, int):
        return Decimal(value)
    if isinstance(value, dict):
        return {k: _freeze(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [_freeze(v) for v in value]
    raise TypeError(f"unsupported value {value!r}")


CONDITIONS = {
    core.COND_LOCK_FREE: lambda item, v: item is None,
    core.COND_LOCK_OWNER: lambda item, v: item is not None and item.get("owner") == v[":me"],
    core.COND_LOCK_TAKEOVER: lambda item, v: item is not None and item.get("owner") == v[":old"],
    core.COND_LOCK_DELETE: lambda item, v: item is not None and item.get("owner") == v[":me"] and (
        item.get("phase") == v[":deleting"] or item.get("preempt_requested") == v[":false"]),
    core.COND_LOCK_PREEMPT: lambda item, v: item is not None and item.get("owner") == v[":old"]
    and item.get("phase") != v[":deleting"],
    core.COND_LOCK_VERIFYING: lambda item, v: item is not None and item.get("owner") == v[":me"]
    and item.get("preempt_requested") == v[":false"],
}


class FakeTable:
    def __init__(self, world):
        self.world = world
        self.items = {}

    @staticmethod
    def _key(key):
        return (key["pk"], key["sk"])

    def _check(self, expression, names, values, condition):
        text = (expression or "") + " " + (condition or "")
        used_names = set(re.findall(r"#\w+", text))
        used_values = set(re.findall(r":\w+", text))
        if used_names != set(names or {}) or used_values != set(values or {}):
            raise err("ValidationException", "ddb", f"unused or undefined placeholders in {text!r}")

    def _condition(self, item, condition, values):
        if condition is None:
            return
        check = CONDITIONS.get(condition)
        if check is None:
            raise AssertionError(f"unsupported ConditionExpression {condition!r}")
        if not check(item, values or {}):
            raise err("ConditionalCheckFailedException", "ddb")

    def get_item(self, Key, ConsistentRead=False):
        self.world._call("ddb", "get_item", Key)
        item = self.items.get(self._key(Key))
        return {"Item": copy.deepcopy(item)} if item is not None else {}

    def put_item(self, Item, ConditionExpression=None, **kw):
        self.world._call("ddb", "put_item", Item)
        self._check(None, kw.get("ExpressionAttributeNames"), kw.get("ExpressionAttributeValues"), ConditionExpression)
        self._condition(self.items.get(self._key(Item)), ConditionExpression, kw.get("ExpressionAttributeValues"))
        self.items[self._key(Item)] = _freeze(Item)
        return {}

    def delete_item(self, Key, ConditionExpression=None, ExpressionAttributeNames=None,
                    ExpressionAttributeValues=None):
        self.world._call("ddb", "delete_item", Key)
        self._check(None, ExpressionAttributeNames, ExpressionAttributeValues, ConditionExpression)
        self._condition(self.items.get(self._key(Key)), ConditionExpression, ExpressionAttributeValues)
        self.items.pop(self._key(Key), None)
        return {}

    def update_item(self, Key, UpdateExpression, ExpressionAttributeNames=None, ExpressionAttributeValues=None,
                    ConditionExpression=None, ReturnValues="NONE"):
        self.world._call("ddb", "update_item", Key)
        names, values = ExpressionAttributeNames or {}, ExpressionAttributeValues or {}
        self._check(UpdateExpression, names, values, ConditionExpression)
        item = self.items.get(self._key(Key))
        self._condition(item, ConditionExpression, values)
        if not UpdateExpression.startswith("SET "):
            raise AssertionError(f"unsupported UpdateExpression {UpdateExpression!r}")
        new = copy.deepcopy(item) if item is not None else dict(Key)
        for clause in UpdateExpression[4:].split(", "):
            path, placeholder = [p.strip() for p in clause.split(" = ")]
            parts = [names.get(p, p) for p in path.split(".")]
            target = new
            for part in parts[:-1]:
                if not isinstance(target.get(part), dict):
                    raise err("ValidationException", "ddb", "The document path provided is invalid")
                target = target[part]
            target[parts[-1]] = _freeze(values[placeholder])
        self.items[self._key(Key)] = new
        return {"Attributes": copy.deepcopy(new)} if ReturnValues == "ALL_NEW" else {}


class FakeEc2:
    def __init__(self, world):
        self.world = world

    def __getattr__(self, name):
        method = getattr(self.world, "ec2_" + name, None)
        if method is None:
            raise AttributeError(name)

        def run(**kw):
            self.world._call("ec2", name, kw)
            return method(**kw)
        return run


class FakeSimple:
    def __init__(self, world, service):
        self.world, self.service = world, service

    def get_parameter(self, Name):
        self.world._call("ssm", "get_parameter", Name)
        if Name not in self.world.ssm:
            raise err("ParameterNotFound", "get_parameter")
        return {"Parameter": {"Name": Name, "Value": self.world.ssm[Name]}}

    def describe_execution(self, executionArn):
        self.world._call("sfn", "describe_execution", executionArn)
        if executionArn not in self.world.executions:
            raise err("ExecutionDoesNotExist", "describe_execution")
        return {"executionArn": executionArn, "status": self.world.executions[executionArn]}


class FakeWorld:
    def __init__(self, *, instance_state="stopped", with_volumes=True):
        self.clock = T0
        self.journal = []
        self.injections = []
        self.callbacks = []
        self.violations = []
        self.sns = []
        self.deleted = []
        self.deleted_snapshots = []
        self.recycle_bin = []
        self.ever_verified = {role: set() for role in core.ROLES}
        self.enforce_retention_iam = True
        self.page_size = 0
        self.current_lambda = None
        self.always = {}  # method -> error code that every call of the method raises
        self.executions = {}
        self.current_execution = None
        self.ssm = {"/agent-host/config/root_volume_gb": "30", "/agent-host/config/data_volume_gb": "100",
                    "/agent-host/config/volume_parking": "enabled"}
        self.table = FakeTable(self)
        self.volumes, self.snapshots, self.versions, self.max_version = {}, {}, {}, {"root": 1, "data": 1}
        self.tokens, self.serial = {}, 0
        self.snapshot_fails = False
        self.instance = {"InstanceId": INSTANCE, "State": {"Name": instance_state},
                         "LaunchTime": T0 - timedelta(hours=2), "RootDeviceName": "/dev/sda1",
                         "mappings": {}, "Tags": [], "transition": None}
        if with_volumes:
            for role in core.ROLES:
                vid = "vol-%s000000000001" % role
                self._add_volume(vid, role, 30 if role == "root" else 100, attach=True)

    # --- plumbing ---------------------------------------------------------
    def client(self, name):
        return FakeEc2(self) if name == "ec2" else FakeSimple(self, name)

    def ec2(self):
        return FakeEc2(self)

    def now(self):
        self._tick()
        return self.clock

    def advance(self, seconds):
        self.clock += timedelta(seconds=seconds)
        self._tick()

    def install(self, test):
        """Points awsio and the handlers at this world for the test's duration."""
        _install_modules()
        _STATE["world"] = self
        awsio._CLIENTS.clear()
        env = {"INSTANCE_ID": INSTANCE, "PROJECT": "agent-host", "KMS_KEY_ARN": KMS, "AVAILABILITY_ZONE": "us-east-1a",
               "ROOT_DEVICE_NAME": "/dev/sda1", "DATA_DEVICE_NAME": "/dev/sdg", "ROOT_VOLUME_NAME": "agent-host-root",
               "DATA_VOLUME_NAME": "agent-host-data", "ROOT_SIZE_PARAM": "/agent-host/config/root_volume_gb",
               "DATA_SIZE_PARAM": "/agent-host/config/data_volume_gb",
               "ENABLED_PARAM": "/agent-host/config/volume_parking", "TABLE_NAME": "agent-host-parking",
               "DEFAULT_INIT_RATE": "0", "KEEP_LAST": "3", "KEEP_DAILY_DAYS": "7", "MAX_DELETES": "20",
               "RETENTION_DRY_RUN": "0"}
        self.logs = io.StringIO()
        patches = [mock.patch.dict(os.environ, env), mock.patch.object(awsio, "now", self.now),
                   mock.patch("sys.stdout", self.logs)]
        for p in patches:
            p.start()
            test.addCleanup(p.stop)
        test.addCleanup(_STATE.update, world=None)
        test.addCleanup(awsio._CLIENTS.clear)
        return self

    def _call(self, service, method, args):
        index = len(self.journal)
        lock = self.table.items.get(("lock", "lock")) or {}
        self.journal.append({"i": index, "service": service, "method": method, "exec": self.current_execution,
                             "lambda": self.current_lambda, "lock_owner": lock.get("owner"),
                             "lock_action": lock.get("action"), "args": args})
        for cb in list(self.callbacks):
            if cb["method"] == method and cb["seen"] == cb["nth"]:
                cb["fn"](self)
            if cb["method"] == method:
                cb["seen"] += 1
        if method in self.always:
            raise err(self.always[method], method)
        for inj in list(self.injections):
            if inj.get("index") is not None:
                if inj["index"] == index:
                    inj["sticky_method"] = method
                    inj["done"] = True
                    raise err(inj["code"], method)
                if inj["sticky"] and inj.get("sticky_method") == method:
                    raise err(inj["code"], method)
                continue
            hit = inj["method"] == method and inj["seen"] == inj["nth"]
            if inj["method"] == method:
                inj["seen"] += 1
            if hit and not inj.get("done"):
                inj["done"] = True
                raise err(inj["code"], method)
        if method in MUTATING:
            self._check_lock_holder(method)

    def inject(self, method, nth, code):
        self.injections.append({"method": method, "nth": nth, "seen": 0, "code": code})

    def inject_at(self, index, code, sticky=False):
        """Fails the call at journal position index; sticky also fails later calls of that method."""
        self.injections.append({"index": index, "code": code, "sticky": sticky, "method": None})

    def on_call(self, method, nth, fn):
        self.callbacks.append({"method": method, "nth": nth, "seen": 0, "fn": fn})

    def calls(self, method=None):
        return [j for j in self.journal if method is None or j["method"] == method]

    def mutations(self):
        return [j for j in self.journal if j["method"] in MUTATING]

    def _check_lock_holder(self, method):
        if self.current_execution is None:
            return
        lock = self.table.items.get(("lock", "lock"))
        if lock is None or lock.get("owner") != self.current_execution:
            self.violations.append(f"I4: {method} without holding the lock")

    # --- model ------------------------------------------------------------
    def _next_id(self, prefix):
        self.serial += 1
        return f"{prefix}-{self.serial:017x}"

    def _add_volume(self, vid, role, size, *, attach, version=1, snapshot_id=None, tags=None):
        device = {"root": "/dev/sda1", "data": "/dev/sdg"}[role]
        self.volumes[vid] = {"VolumeId": vid, "Size": size, "State": "in-use" if attach else "available",
                             "Attachments": [], "Encrypted": True, "KmsKeyId": KMS, "SnapshotId": snapshot_id,
                             "AvailabilityZone": "us-east-1a", "VolumeType": "gp3",
                             "Tags": tags or role_tags(role, Name=f"agent-host-{role}"), "ready_at": None}
        self.versions[vid] = version
        if attach:
            self.volumes[vid]["Attachments"] = [{"InstanceId": INSTANCE, "Device": device, "State": "attached",
                                                 "VolumeId": vid}]
            self.instance["mappings"][device] = vid

    def role_of(self, resource):
        return core.tags_of(resource).get(core.TAG_ROLE)

    def _tick(self):
        for vol in self.volumes.values():
            if vol["State"] == "creating" and self.clock >= vol["ready_at"]:
                vol["State"] = "available"
            if vol["State"] == "detaching" and self.clock >= vol["ready_at"]:
                device = vol["Attachments"][0]["Device"]
                vol["Attachments"] = []
                vol["State"] = "available"
                self.instance["mappings"].pop(device, None)
        for snap in self.snapshots.values():
            if snap["State"] == "pending":
                if self.snapshot_fails and snap["fails"]:
                    snap["State"] = "error"
                    continue
                elapsed = (self.clock - snap["StartTime"]).total_seconds()
                if elapsed >= snap["duration"]:
                    snap["State"], snap["Progress"] = "completed", "100%"
                else:
                    snap["Progress"] = f"{int(elapsed * 100 / snap['duration'])}%"
        trans = self.instance["transition"]
        if trans and self.clock >= trans["at"]:
            self.instance["State"]["Name"] = trans["to"]
            self.instance["transition"] = None

    def _public_volume(self, vol):
        return {k: copy.deepcopy(v) for k, v in vol.items() if k != "ready_at"}

    def _public_snapshot(self, snap):
        return {k: copy.deepcopy(v) for k, v in snap.items() if k not in ("duration", "fails", "version")}

    def _bump_max(self, role, version):
        self.max_version[role] = max(self.max_version[role], version)

    # --- external events (tests) ------------------------------------------
    def run_instance(self):
        """Pretend the instance ran and wrote data on its attached volumes."""
        self._tick()
        for vol in self.volumes.values():
            if vol["Attachments"] and vol["State"] == "in-use":
                self.versions[vol["VolumeId"]] += 1
                self._bump_max(self.role_of(vol), self.versions[vol["VolumeId"]])

    def force_instance_state(self, state, launch=None):
        self.instance["State"]["Name"] = state
        self.instance["transition"] = None
        if launch:
            self.instance["LaunchTime"] = launch

    def stop_instance(self):
        self.instance["State"]["Name"] = "stopping"
        self.instance["transition"] = {"at": self.clock + timedelta(seconds=STOP_SECONDS), "to": "stopped"}

    # --- EC2 API ------------------------------------------------------------
    def ec2_describe_instances(self, InstanceIds=None, **kw):
        self._tick()
        inst = {k: copy.deepcopy(v) for k, v in self.instance.items() if k not in ("mappings", "transition")}
        inst["BlockDeviceMappings"] = [
            {"DeviceName": dev, "Ebs": {"VolumeId": vid, "Status": "attached"}}
            for dev, vid in self.instance["mappings"].items()]
        return {"Reservations": [{"Instances": [inst]}]}

    @staticmethod
    def _match(resource, filters):
        tags = core.tags_of(resource)
        for flt in filters or []:
            name, wanted = flt["Name"], flt["Values"]
            if name.startswith("tag:"):
                ok = tags.get(name[4:]) in wanted
            elif name == "attachment.instance-id":
                ok = any(a["InstanceId"] in wanted for a in resource.get("Attachments", []))
            elif name == "status":
                ok = resource.get("State") in wanted
            elif name == "snapshot-id":
                ok = resource.get("SnapshotId") in wanted
            else:
                raise AssertionError(f"unsupported filter {name}")
            if not ok:
                return False
        return True

    def ec2_describe_volumes(self, VolumeIds=None, Filters=None, **kw):
        self._tick()
        if VolumeIds is not None:
            missing = [v for v in VolumeIds if v not in self.volumes]
            if missing:
                raise err("InvalidVolume.NotFound", "describe_volumes")
            vols = [self.volumes[v] for v in VolumeIds]
        else:
            vols = list(self.volumes.values())
        return {"Volumes": [self._public_volume(v) for v in vols if self._match(v, Filters)]}

    def ec2_describe_snapshots(self, SnapshotIds=None, OwnerIds=None, Filters=None, NextToken=None, **kw):
        self._tick()
        if SnapshotIds is not None:
            if any(s not in self.snapshots for s in SnapshotIds):
                raise err("InvalidSnapshot.NotFound", "describe_snapshots")
            snaps = [self.snapshots[s] for s in SnapshotIds]
        else:
            snaps = list(self.snapshots.values())
        found = [self._public_snapshot(s) for s in snaps if self._match(s, Filters)]
        if not self.page_size:
            return {"Snapshots": found}
        start = int(NextToken or 0)
        page = {"Snapshots": found[start:start + self.page_size]}
        if start + self.page_size < len(found):
            page["NextToken"] = str(start + self.page_size)
        return page

    def ec2_delete_snapshot(self, SnapshotId):
        self._tick()
        snap = self.snapshots.get(SnapshotId)
        if snap is None:
            raise err("InvalidSnapshot.NotFound", "delete_snapshot")
        tags = core.tags_of(snap)
        if self.enforce_retention_iam and not self._retention_iam_allows(tags):
            raise err("UnauthorizedOperation", "delete_snapshot")
        self._check_snapshot_deletion(snap, tags)
        self.snapshots.pop(SnapshotId)
        entry = {"snapshot_id": SnapshotId, "role": tags.get(core.TAG_ROLE), "at": self.clock}
        self.deleted_snapshots.append(entry)
        if tags.get(core.TAG_PARKING) == "cycle":  # the Recycle Bin rule matches by this tag
            self.recycle_bin.append({**entry, "snapshot": snap})
        return {}

    @staticmethod
    def _retention_iam_allows(tags):
        for key, wanted in RETENTION_IAM_EQUALS.items():
            allowed = wanted if isinstance(wanted, tuple) else (wanted,)
            if tags.get(key) not in allowed:
                return False
        return "AgentHostVerified" in tags and "AgentHostRetain" not in tags

    def _check_snapshot_deletion(self, snap, tags):
        """I6-I9: retention never removes the last verified, an unverified or in-use snapshot."""
        sid, role = snap["SnapshotId"], tags.get(core.TAG_ROLE)
        if snap["State"] != "completed" or core.TAG_VERIFIED not in tags:
            self.violations.append(f"I7: {sid} deleted without being completed and verified")
        if any(v.get("SnapshotId") == sid for v in self.volumes.values()):
            self.violations.append(f"I8: {sid} deleted while a volume was created from it")
        newer = [s for s in self.snapshots.values() if s["SnapshotId"] != sid
                 and core.tags_of(s).get(core.TAG_ROLE) == role and core.TAG_VERIFIED in core.tags_of(s)
                 and s["State"] == "completed" and s["StartTime"] > snap["StartTime"]]
        if core.TAG_VERIFIED in tags and not newer:
            self.violations.append(f"I6: {sid} was the newest verified {role} snapshot")
        if self.current_lambda is not None:
            lock = self.table.items.get(("lock", "lock")) or {}
            if (self.current_lambda != "retention" or lock.get("owner") != self.current_execution
                    or lock.get("action") != "reconcile"):
                self.violations.append(f"I9: {sid} deleted outside the reconcile retention step")
    def ec2_create_tags(self, Resources, Tags):
        for rid in Resources:
            target = (self.instance if rid.startswith("i-") else self.volumes.get(rid) or self.snapshots.get(rid))
            if target is None:
                raise err("InvalidID", "create_tags")
            current = {t["Key"]: t["Value"] for t in target.setdefault("Tags", [])}
            current.update({t["Key"]: t["Value"] for t in Tags})
            target["Tags"] = [{"Key": k, "Value": v} for k, v in current.items()]
        return {}

    def ec2_create_volume(self, **kw):
        token = kw.get("ClientToken")
        if token and token in self.tokens:
            return self._public_volume(self.volumes[self.tokens[token]])
        assert kw.get("Encrypted") is True and kw.get("KmsKeyId") and kw.get("AvailabilityZone")
        snap = self.snapshots[kw["SnapshotId"]]
        if kw["Size"] < snap["VolumeSize"]:
            raise err("InvalidParameterValue", "create_volume")
        tags = kw["TagSpecifications"][0]["Tags"]
        role = {t["Key"]: t["Value"] for t in tags}["AgentHostRole"]
        vid = self._next_id("vol")
        self._add_volume(vid, role, kw["Size"], attach=False, version=snap["version"],
                         snapshot_id=kw["SnapshotId"], tags=copy.deepcopy(tags))
        vol = self.volumes[vid]
        vol["State"], vol["ready_at"] = "creating", self.clock + timedelta(seconds=VOLUME_CREATE_SECONDS)
        vol["KmsKeyId"] = kw["KmsKeyId"]
        if "VolumeInitializationRate" in kw:
            vol["VolumeInitializationRate"] = kw["VolumeInitializationRate"]
        if token:
            self.tokens[token] = vid
        return self._public_volume(vol)

    def ec2_create_snapshot(self, VolumeId, Description="", TagSpecifications=None):
        vol = self.volumes.get(VolumeId)
        if vol is None:
            raise err("InvalidVolume.NotFound", "create_snapshot")
        sid = self._next_id("snap")
        tags = copy.deepcopy(TagSpecifications[0]["Tags"]) if TagSpecifications else []
        self.snapshots[sid] = {
            "SnapshotId": sid, "VolumeId": VolumeId, "State": "pending", "Progress": "0%", "StartTime": self.clock,
            "VolumeSize": vol["Size"], "Encrypted": vol["Encrypted"], "KmsKeyId": vol["KmsKeyId"], "Tags": tags,
            "OwnerId": "123456789012", "Description": Description, "duration": SNAPSHOT_SECONDS,
            "fails": self.snapshot_fails, "version": self.versions[VolumeId]}
        return {"SnapshotId": sid, "VolumeId": VolumeId, "State": "pending"}

    def ec2_attach_volume(self, Device, InstanceId, VolumeId):
        self._tick()
        vol = self.volumes.get(VolumeId)
        if vol is None:
            raise err("InvalidVolume.NotFound", "attach_volume")
        if vol["State"] != "available":
            raise err("VolumeInUse", "attach_volume")
        if Device in self.instance["mappings"]:
            raise err("InvalidParameterValue", "attach_volume")
        vol["Attachments"] = [{"InstanceId": InstanceId, "Device": Device, "State": "attached", "VolumeId": VolumeId}]
        vol["State"] = "in-use"
        self.instance["mappings"][Device] = VolumeId
        return {"Device": Device, "InstanceId": InstanceId, "VolumeId": VolumeId, "State": "attaching"}

    def ec2_detach_volume(self, VolumeId, InstanceId=None, Device=None):
        self._tick()
        vol = self.volumes.get(VolumeId)
        if vol is None:
            raise err("InvalidVolume.NotFound", "detach_volume")
        if not vol["Attachments"]:
            raise err("IncorrectState", "detach_volume")
        if self.instance["State"]["Name"] in ("running", "pending"):
            self.violations.append(f"I3: {self.role_of(vol)} volume detached while the instance is "
                                   f"{self.instance['State']['Name']}")
        vol["State"], vol["ready_at"] = "detaching", self.clock + timedelta(seconds=DETACH_SECONDS)
        return {"VolumeId": VolumeId, "State": "detaching"}

    def ec2_start_instances(self, InstanceIds):
        self._tick()
        if self.instance["State"]["Name"] != "stopped":
            raise err("IncorrectInstanceState", "start_instances")
        if "/dev/sda1" not in self.instance["mappings"]:
            raise err("IncorrectInstanceState", "start_instances", "no root volume")
        self.instance["State"]["Name"] = "pending"
        self.instance["LaunchTime"] = self.clock
        self.instance["transition"] = {"at": self.clock + timedelta(seconds=START_SECONDS), "to": "running"}
        return {"StartingInstances": [{"InstanceId": InstanceIds[0]}]}

    def ec2_delete_volume(self, VolumeId):
        self._tick()
        vol = self.volumes.get(VolumeId)
        if vol is None:
            raise err("InvalidVolume.NotFound", "delete_volume")
        if vol["State"] != "available":
            raise err("VolumeInUse", "delete_volume")
        self._check_deletion(vol)
        self.deleted.append({"volume_id": VolumeId, "role": self.role_of(vol), "at": self.clock})
        self.volumes.pop(VolumeId)

    def _check_deletion(self, vol):
        """I1: the deleted volume's data is safe in a verified snapshot."""
        for snap in self.snapshots.values():
            tags = core.tags_of(snap)
            if (snap["VolumeId"] == vol["VolumeId"] and snap["State"] == "completed"
                    and snap["version"] == self.versions[vol["VolumeId"]]
                    and core.TAG_VERIFIED in tags and snap["StartTime"] > core.parse_time(tags[core.TAG_STOP_REF])
                    and self.instance["State"]["Name"] == "stopped"):
                return
        self.violations.append(f"I1: {vol['VolumeId']} deleted without a verified, current snapshot")

    # --- invariants ----------------------------------------------------------
    def check_invariants(self):
        """I2: each role keeps a live volume or a verified snapshot holding the newest data."""
        self._tick()
        for role in core.ROLES:
            verified_now = {s["SnapshotId"] for s in self.snapshots.values()
                            if self.role_of(s) == role and core.TAG_VERIFIED in core.tags_of(s)}
            self.ever_verified[role] |= verified_now
            if self.ever_verified[role] and not verified_now:
                self.violations.append(f"I6: no verified {role} snapshot is left")
            newest = self.max_version[role]
            live = any(self.role_of(v) == role and self.versions[v["VolumeId"]] == newest
                       for v in self.volumes.values())
            safe = any(self.role_of(s) == role and s["State"] == "completed" and s["version"] == newest
                       and core.TAG_VERIFIED in core.tags_of(s) for s in self.snapshots.values())
            if not (live or safe):
                self.violations.append(f"I2: the newest {role} data (v{newest}) is neither live nor verified")
        return list(self.violations)

    def park_manually(self):
        """A previous successful park: verified snapshots, no volumes, stopped instance."""
        for role in core.ROLES:
            vid = "vol-%s000000000001" % role
            sid = self._next_id("snap")
            self.snapshots[sid] = {
                "SnapshotId": sid, "VolumeId": vid, "State": "completed", "Progress": "100%",
                "StartTime": T0 - timedelta(hours=1), "VolumeSize": self.volumes[vid]["Size"], "Encrypted": True,
                "KmsKeyId": KMS, "OwnerId": "123456789012", "duration": 0, "fails": False,
                "version": self.versions[vid],
                "Tags": role_tags(role, ManagedBy="agent-host-parking", AgentHostCycle="p-previous", AgentHostVerified="p-previous",
                                  AgentHostParking="cycle", AgentHostStopRef=core.iso(T0 - timedelta(hours=2)))}
            self.volumes.pop(vid)
        self.instance["mappings"].clear()
        return self


def lock_item(world):
    item = world.table.items.get(("lock", "lock"))
    return awsio.plain(copy.deepcopy(item)) if item else None


__all__ = ["FakeWorld", "ClientError", "CONFIG", "lock_item"]
