"""Endpoint tests of the volume parking UX of lambda/control (#62) with stubbed AWS clients.

Reuses the harness of control_handler_test.py. Run directly with python3 or through
tests/static/control-parking.bats. No network, no credentials.
"""

import contextlib
import io
import json
import os
import sys
import time
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).parent))

import control_handler_test as base  # noqa: E402

import parking  # noqa: E402  (lambda/control is on sys.path through the harness)

ops = base.ops

event = base.event
good_cookie = base.good_cookie
client_error = base.client_error
FAKES = base.FAKES
CALLS = base.CALLS
ENV = base.ENV
PARKING_ENV = base.PARKING_ENV
ARN = base.ARN

CYCLE_P = "p-20261226T100000Z-1a2b3c"
CYCLE_R = "r-20261226T100000Z-1a2b3c"
SNAP_ROOT = "snap-0123456789abcdef0"
SNAP_DATA = "snap-0123456789abcdef1"
GIB = 2 ** 30


def iso(seconds_ago=0):
    moment = datetime.now(timezone.utc) - timedelta(seconds=seconds_ago)
    return moment.strftime("%Y-%m-%dT%H:%M:%SZ")


def tag(phase, progress=0, since_ago=60, updated_ago=None, cycle=CYCLE_P, err=None, at=None):
    value = "v=1 phase=%s progress=%s since=%s updated=%s cycle=%s" % (
        phase, progress, iso(since_ago), iso(since_ago if updated_ago is None else updated_ago), cycle)
    if at:
        value += " at=" + at
    if err:
        value += " err=" + err
    return [{"Key": "DataState", "Value": value}]


class ParkingEC2(base.FakeEC2):
    def __init__(self):
        super().__init__()
        self.transition = None
        self.snapshots = []
        self.cycle_snapshots = []
        self.snapshot_calls = []
        self.snapshot_error = None

    def describe_instances(self, InstanceIds):  # noqa: N803
        response = super().describe_instances(InstanceIds)
        if self.transition:
            response["Reservations"][0]["Instances"][0]["StateTransitionReason"] = self.transition
        return response

    def describe_snapshots(self, **kwargs):
        CALLS.append("ec2.describe_snapshots")
        self.snapshot_calls.append(kwargs)
        if self.snapshot_error:
            raise self.snapshot_error
        assert kwargs["OwnerIds"] == ["self"]
        if "Filters" in kwargs:
            return {"Snapshots": list(self.cycle_snapshots)}
        ids = kwargs["SnapshotIds"]
        return {"Snapshots": [s for s in self.snapshots if s["SnapshotId"] in ids]}


def ddb_state(**fields):
    item = {}
    for key, value in fields.items():
        if key == "last_verified_snapshots":
            item[key] = {"M": {role: ({"S": v} if isinstance(v, str) else {"M": {"snapshot_id": {"S": v["snapshot_id"]}}})
                               for role, v in value.items()}}
        else:
            item[key] = {"S": value}
    return item


def ddb_history(outcome, durations, rate=0):
    return {"outcome": {"S": outcome}, "volume_initialization_rate_mibps": {"N": str(rate)},
            "phase_durations_s": {"M": {k: {"N": str(v)} for k, v in durations.items()}}}


class ParkingTest(unittest.TestCase):
    ssm = base.ControlTest.ssm
    call = base.ControlTest.call
    body = base.ControlTest.body

    @property
    def ec2(self):
        return FAKES["ec2"]

    @property
    def ddb(self):
        return FAKES["dynamodb"]

    @property
    def sfn(self):
        return FAKES["stepfunctions"]

    @property
    def scheduler(self):
        return FAKES["scheduler"]

    def setUp(self):
        base.ControlTest.setUp(self)
        FAKES["ec2"] = ParkingEC2()
        os.environ.update(PARKING_ENV)
        self.ec2.state = "stopped"
        self.cookie = good_cookie()

    def tearDown(self):
        for name in PARKING_ENV:
            os.environ.pop(name, None)

    def get(self, path):
        return self.call(event("GET", path, cookie=self.cookie))

    def status(self):
        response = self.get("/api/status")
        self.assertEqual(response["statusCode"], 200)
        return self.body(response)["volume_parking"]

    def log_lines(self):
        return [json.loads(line) for line in self.out.getvalue().strip().splitlines()]

    # 1
    def test_status_parking_block_phases(self):
        cases = [
            ("stopped", tag("restore:creating"), "restoring", "start", "default", 5),
            ("stopped", tag("restore:attaching"), "attaching", "start", "default", 5),
            ("pending", tag("restore:starting"), "booting", "start", "default", 5),
            ("running", tag("started", 100), "waiting_host", "start", "default", 5),
            ("stopping", tag("started", 100), "stopping", "stop", "default", 5),
            ("stopped", tag("park:detaching"), "stopping", "stop", "default", 5),
            ("stopped", tag("park:snapshotting", 5), "backing_up", "stop", "default", 15),
            ("stopped", tag("reconcile:inspecting"), "reconciling", "idle", "none", 5),
            ("stopped", tag("parked", 100), "parked", "idle", "none", 30),
            ("stopped", tag("failed", 0, err="snapshot_error"), "failed", "failed", "none", 30),
            ("stopped", [], "legacy", "legacy", "none", 5),
        ]
        for state, tags, step, flow, basis, poll in cases:
            with self.subTest(state=state, step=step):
                self.ec2.state = state
                self.ec2.tags = tags
                block = self.status()
                self.assertEqual((block["step"], block["flow"], block["eta_basis"], block["poll_after_s"]),
                                 (step, flow, basis, poll))
                self.assertIn("phase", block)
                self.assertIn("progress", block)

    # 2
    def test_status_live_snapshot_progress(self):
        self.ec2.tags = tag("park:snapshotting", 10, cycle=CYCLE_P)
        self.ec2.cycle_snapshots = [
            {"SnapshotId": SNAP_ROOT, "Progress": "30%", "VolumeSize": 30},
            {"SnapshotId": SNAP_DATA, "Progress": "60%", "VolumeSize": 100},
        ]
        self.assertEqual(self.status()["progress"], 53)
        call = self.ec2.snapshot_calls[0]
        self.assertEqual(call["OwnerIds"], ["self"])
        self.assertEqual(call["Filters"], [
            {"Name": "tag:AgentHostCycle", "Values": [CYCLE_P]},
            {"Name": "tag:AgentHostInstance", "Values": ["i-test"]},
        ])
        self.status()
        self.assertEqual(len(self.ec2.snapshot_calls), 1)
        self.clock[0] += 16
        self.status()
        self.assertEqual(len(self.ec2.snapshot_calls), 2)

    # 3
    def test_status_eta_uses_history_and_caches_it(self):
        self.ec2.tags = tag("restore:creating", since_ago=5)
        self.ddb.history["history#restore"] = [
            ddb_history("started", {"restore:creating": 100, "restore:attaching": 10}),
            ddb_history("started", {"restore:creating": 200}),
        ]
        block = self.status()
        self.assertEqual(block["eta_basis"], "history")
        self.assertEqual(block["eta_samples"], 2)
        self.assertEqual(len(self.ddb.query_calls), 1)
        query = self.ddb.query_calls[0]
        self.assertEqual(query["ScanIndexForward"], False)
        self.assertEqual(query["Limit"], 10)
        self.status()
        self.assertEqual(len(self.ddb.query_calls), 1)
        self.clock[0] += 61
        self.status()
        self.assertEqual(len(self.ddb.query_calls), 2)

    def status_body(self):
        response = self.get("/api/status")
        self.assertEqual(response["statusCode"], 200)
        return self.body(response)

    def test_status_cost_model_is_parked_without_the_always_on_ebs_figure(self):
        self.ec2.tags = tag("parked", 100)
        cost = self.status_body()["cost"]
        self.assertEqual(cost["model"], "parked")
        self.assertNotIn("ebs_monthly_usd_estimate", cost)
        volumes = round(float(os.environ["EBS_GB"]) *
                        float(os.environ["EBS_GB_MONTH_USD"]) / 730, 4)
        self.assertEqual(cost["volumes_hourly_usd"], volumes)
        running = round(cost["hourly_usd"] + volumes, 4)
        self.assertEqual(cost["running_hourly_usd"], running)
        self.assertEqual(cost["pin_daily_usd"], round(running * 24, 2))
        self.assertEqual(cost["session_usd"], 0)

    def test_status_parked_start_eta_uses_restore_history_and_caches_it(self):
        self.ec2.tags = tag("parked", 100)
        self.ddb.history["history#restore"] = [
            ddb_history("started", {"restore:creating": 6, "restore:attaching": 7}),
            ddb_history("started", {"restore:creating": 8}),
        ]
        block = self.status()
        self.assertEqual(block["start_eta"]["eta_basis"], "history")
        self.assertEqual(block["start_eta"]["eta_samples"], 2)
        self.assertIsNone(block["eta_s"])
        self.assertEqual(len(self.ddb.query_calls), 1)
        self.status()
        self.assertEqual(len(self.ddb.query_calls), 1)
        self.clock[0] += 61
        self.status()
        self.assertEqual(len(self.ddb.query_calls), 2)

    def test_status_parked_start_eta_survives_dynamodb_errors(self):
        self.ec2.tags = tag("parked", 100)
        self.ddb.error = client_error("AccessDeniedException")
        response = self.get("/api/status")
        self.assertEqual(response["statusCode"], 200)
        block = self.body(response)["volume_parking"]
        self.assertEqual(block["start_eta"]["eta_basis"], "default")
        self.assertTrue(any(line.get("event") == "aws_error" for line in self.log_lines()))

    def test_status_start_eta_is_absent_while_running(self):
        self.ec2.state = "running"
        self.ec2.tags = tag("started", 100)
        self.assertIsNone(self.status()["start_eta"])

    def test_parking_info_marks_the_upper_bound_without_full_snapshot_size(self):
        self.info_fixture()
        self.assertIs(self.body(self.get("/api/parking"))["cost"]["parked_monthly_upper_bound"], False)
        for snap in self.ec2.snapshots:
            snap.pop("FullSnapshotSizeInBytes")
        cost = self.body(self.get("/api/parking"))["cost"]
        self.assertIs(cost["parked_monthly_upper_bound"], True)
        self.assertEqual(cost["parked_monthly_usd_estimate"], round(130 * 0.05, 2))

    def test_start_contract_is_unchanged_by_the_start_eta(self):
        self.ec2.tags = tag("parked", 100)
        response = self.call(event("POST", "/api/start", cookie=self.cookie, body={"fast": False}))
        self.assertEqual(response["statusCode"], 202)
        data = self.body(response)
        self.assertEqual(data["restore"], "started")
        self.assertEqual(data["phase"], "restore:requested")

    # 4
    def test_status_survives_dynamodb_errors(self):
        self.ec2.tags = tag("restore:creating")
        self.ddb.error = client_error("AccessDeniedException")
        response = self.get("/api/status")
        self.assertEqual(response["statusCode"], 200)
        self.assertEqual(self.body(response)["volume_parking"]["eta_basis"], "default")
        self.assertTrue(any(line.get("event") == "aws_error" and line.get("code") == "AccessDeniedException"
                            for line in self.log_lines()))

    def test_status_survives_snapshot_errors(self):
        self.ec2.tags = tag("park:snapshotting", 42)
        self.ec2.snapshot_error = client_error("UnauthorizedOperation")
        block = self.status()
        self.assertEqual(block["progress"], 42)

    # 5
    def test_status_hostile_cycle_never_reaches_describe_snapshots(self):
        for cycle in ("../../x", "p-1", "p-20261226T100000Z-ZZZZZZ", "r-20261226T100000Z-1a2b3c"[:-1]):
            self.ec2.tags = tag("park:snapshotting", 20, cycle=cycle)
            self.assertEqual(self.status()["progress"], 20)
        self.assertEqual(self.ec2.snapshot_calls, [])

    # 6
    def test_start_fast_passes_configured_rate(self):
        def start(body):
            return self.call(event("POST", "/api/start", cookie=self.cookie, body=body))

        response = start({"fast": True})
        self.assertEqual(response["statusCode"], 202)
        self.assertTrue(self.body(response)["fast"])
        self.assertEqual(
            self.sfn.started[-1]["input"],
            '{"action":"restore","requested_by":"control_app","volume_initialization_rate_mibps":300}')
        for body in ({"fast": False}, {}, None):
            self.sfn.started.clear()
            self.sfn.running = []
            self.assertEqual(start(body)["statusCode"], 202)
            self.assertEqual(self.sfn.started[-1]["input"], ops.RESTORE_INPUT)
        self.sfn.started.clear()
        for body in ({"fast": "yes"}, {"rate": 999}, {"fast": True, "x": 1}, {"fast": 1}):
            with self.subTest(body=body):
                self.assertEqual(start(body)["statusCode"], 400)
        self.assertEqual(self.sfn.started, [])

    def test_start_fast_is_rejected_without_parking(self):
        for name in PARKING_ENV:
            os.environ.pop(name, None)
        response = self.call(event("POST", "/api/start", cookie=self.cookie, body={"fast": True}))
        self.assertEqual(response["statusCode"], 400)
        self.assertEqual(self.ec2.started, 0)
        self.assertEqual(self.sfn.started, [])

    # 12
    def info_fixture(self):
        self.ddb.state_item = ddb_state(
            last_verified_snapshots={"root": SNAP_ROOT, "data": {"snapshot_id": SNAP_DATA}},
            last_started_at=iso(7200), last_parked_at=iso(100))
        self.ec2.snapshots = [
            {"SnapshotId": SNAP_ROOT, "VolumeSize": 30, "FullSnapshotSizeInBytes": int(4.1 * GIB),
             "StartTime": datetime.now(timezone.utc) - timedelta(hours=3)},
            {"SnapshotId": SNAP_DATA, "VolumeSize": 100, "FullSnapshotSizeInBytes": int(41.3 * GIB),
             "StartTime": datetime.now(timezone.utc) - timedelta(hours=2)},
        ]
        self.ec2.tags = tag("parked", 100)

    def test_parking_info(self):
        self.info_fixture()
        response = self.get("/api/parking")
        self.assertEqual(response["statusCode"], 200)
        data = self.body(response)
        self.assertEqual(data["data_state"]["phase"], "parked")
        self.assertEqual(data["data_state"]["label_key"], "parked")
        self.assertEqual(data["last_backup"]["data"], {"snapshot_gib": 41.3, "volume_gb": 100})
        self.assertEqual(data["last_backup"]["root"], {"snapshot_gib": 4.1, "volume_gb": 30})
        self.assertAlmostEqual(data["last_backup"]["at"], time.time() - 2 * 3600, delta=5)
        self.assertEqual(data["fast_start"]["rate_mibps"], 300)
        self.assertEqual(data["fast_start"]["snapshot_gib"], 45.4)
        self.assertIsNone(data["fast_start"]["usd_per_gib"])
        self.assertIsNone(data["fast_start"]["estimated_usd"])
        self.assertEqual(data["cost"]["parked_monthly_usd_estimate"], round(45.4 * 0.05, 2))
        self.assertAlmostEqual(data["cost"]["last_cycle"]["hours"], 2.0, delta=0.1)
        self.assertEqual(data["schedule_limits"], {"min_lead_s": 120, "max_days": 7})
        self.assertIs(data["ready_email"], True)
        self.assertIsNone(data["schedule"])
        self.assertNotIn("partial", data)
        self.assertEqual(self.ec2.snapshot_calls[0]["SnapshotIds"], [SNAP_ROOT, SNAP_DATA])
        for secret in ("arn:", "123456789012", SNAP_ROOT):
            self.assertNotIn(secret, json.dumps(data))

    def test_parking_info_price_gives_the_fast_start_cost(self):
        self.info_fixture()
        os.environ["VOLUME_INIT_USD_PER_GIB"] = "0.01"
        fast = self.body(self.get("/api/parking"))["fast_start"]
        self.assertEqual(fast["usd_per_gib"], 0.01)
        self.assertEqual(fast["estimated_usd"], 0.45)

    def test_parking_info_discards_invalid_snapshot_ids(self):
        self.info_fixture()
        self.ddb.state_item = ddb_state(last_verified_snapshots={"root": "snap-xyz", "data": "$(touch x)"})
        data = self.body(self.get("/api/parking"))
        self.assertIsNone(data["last_backup"])
        self.assertEqual(self.ec2.snapshot_calls, [])

    def test_parking_info_degrades_per_read(self):
        self.info_fixture()
        self.scheduler.get_error = client_error("AccessDeniedException")
        response = self.get("/api/parking")
        self.assertEqual(response["statusCode"], 200)
        data = self.body(response)
        self.assertIsNone(data["schedule"])
        self.assertIs(data["partial"], True)
        self.assertIsNotNone(data["last_backup"])

    def test_parking_info_with_every_read_failing_is_a_502(self):
        self.info_fixture()
        self.ddb.error = client_error("AccessDeniedException")
        self.scheduler.get_error = client_error("AccessDeniedException")
        response = self.get("/api/parking")
        self.assertEqual((response["statusCode"], self.body(response)), (502, {"status": "aws_error"}))

    # 13
    def test_parking_info_foreign_schedule_is_hidden(self):
        self.info_fixture()
        good = {
            "Name": "start-once", "GroupName": PARKING_ENV["SCHEDULE_GROUP"],
            "ScheduleExpression": "at(2030-01-01T10:00:00)", "ScheduleExpressionTimezone": "UTC",
            "Description": parking.schedule_description("America/Santiago", True),
            "Target": {"Arn": ARN, "RoleArn": PARKING_ENV["SCHEDULER_ROLE_ARN"], "Input": "{}"},
        }
        self.scheduler.schedule = dict(good)
        mine = self.body(self.get("/api/parking"))["schedule"]
        self.assertEqual(mine, {"at": 1893492000, "tz": "America/Santiago", "fast": True})
        for patch in ({"ScheduleExpression": "rate(5 minutes)"},
                      {"ScheduleExpressionTimezone": "America/Santiago"},
                      {"Target": {**good["Target"], "Arn": ARN + "x"}}):
            with self.subTest(patch=patch):
                self.scheduler.schedule = {**good, **patch}
                self.assertIsNone(self.body(self.get("/api/parking"))["schedule"])

    # 14
    def test_reconcile_only_when_needed(self):
        def reconcile():
            return self.call(event("POST", "/api/reconcile", cookie=self.cookie, body={}))

        self.ec2.tags = tag("parked", 100)
        response = reconcile()
        self.assertEqual((response["statusCode"], self.body(response)), (409, {"status": "not_needed"}))
        self.assertEqual(self.sfn.started, [])
        self.ec2.tags = tag("failed", 0, err="snapshot_error")
        response = reconcile()
        self.assertEqual((response["statusCode"], self.body(response)), (202, {"reconcile": "started"}))
        started = self.sfn.started[0]
        self.assertEqual(started["input"], '{"action":"reconcile","trigger":"manual"}')
        self.assertTrue(started["name"].startswith("reconcile-control_app-"))
        self.sfn.running = [{"name": "reconcile-control_app-x"}]
        self.assertEqual(self.body(reconcile()), {"reconcile": "in_progress"})
        self.assertEqual(len(self.sfn.started), 1)
        # A stalled cycle is reconcilable too; a pending instance never.
        self.sfn.running = []
        self.ec2.tags = tag("park:snapshotting", 5, since_ago=5000, updated_ago=5000)
        self.assertEqual(reconcile()["statusCode"], 202)
        self.ec2.state = "pending"
        self.ec2.tags = tag("failed", 0, err="snapshot_error")
        self.assertEqual(reconcile()["statusCode"], 409)
        bad = self.call(event("POST", "/api/reconcile", cookie=self.cookie, body={"x": 1}))
        self.assertEqual(bad["statusCode"], 400)

    # 15
    def test_routes_without_parking(self):
        for name in PARKING_ENV:
            os.environ.pop(name, None)
        for method, path in (("GET", "/api/parking"), ("PUT", "/api/schedule"),
                             ("DELETE", "/api/schedule"), ("POST", "/api/reconcile")):
            with self.subTest(path=path, method=method):
                CALLS.clear()
                response = self.call(event(method, path, cookie=self.cookie, body={}))
                self.assertEqual((response["statusCode"], self.body(response)), (409, {"status": "parking_disabled"}))
                self.assertFalse([c for c in CALLS if c.startswith(("dynamodb", "scheduler", "sfn"))])
                self.assertNotIn("ec2.describe_instances", CALLS)

    def test_parking_routes_require_a_session_and_the_right_method(self):
        for method, path in (("GET", "/api/parking"), ("PUT", "/api/schedule"),
                             ("DELETE", "/api/schedule"), ("POST", "/api/reconcile")):
            with self.subTest(path=path, method=method):
                CALLS.clear()
                response = self.call(event(method, path, body={}))
                self.assertEqual(response["statusCode"], 401)
                self.assertEqual(CALLS, [])
        self.assertEqual(self.call(event("POST", "/api/parking", cookie=self.cookie, body={}))["statusCode"], 405)
        self.assertEqual(self.call(event("GET", "/api/reconcile", cookie=self.cookie))["statusCode"], 405)

    def test_reconcile_csrf(self):
        for headers in ({"origin": "https://evil.example"}, {"x-agent-host": ""}, {"content-type": "text/plain"}):
            CALLS.clear()
            ev = event("POST", "/api/reconcile", cookie=self.cookie, body={}, headers=headers)
            self.assertEqual(self.call(ev)["statusCode"], 403)
            self.assertEqual(CALLS, [])

    # 16
    def test_parking_config_is_validated(self):
        for name, value in (("SCHEDULE_MAX_DAYS", "30"), ("SCHEDULE_MAX_DAYS", "0"), ("FAST_START_RATE_MIBPS", "50"),
                            ("FAST_START_RATE_MIBPS", "301"), ("SCHEDULER_ROLE_ARN", "x"),
                            ("SCHEDULE_GROUP", "bad group"), ("PARKING_TABLE_NAME", "a"),
                            ("READY_EMAIL", "2"), ("VOLUME_INIT_USD_PER_GIB", "-1"),
                            ("SNAPSHOT_GB_MONTH_USD", "abc")):
            with self.subTest(name=name, value=value):
                os.environ.update(PARKING_ENV)
                os.environ[name] = value
                response = self.get("/api/status")
                self.assertEqual((response["statusCode"], self.body(response)), (500, {"status": "misconfigured"}))
        os.environ.update(PARKING_ENV)
        del os.environ["READY_EMAIL"]
        self.assertEqual(self.get("/api/status")["statusCode"], 500)

    # 17
    def test_logs_keep_to_the_allowlist_with_parking(self):
        self.info_fixture()
        self.ec2.tags = tag("failed", 0, err="snapshot_error")
        self.get("/api/status")
        self.get("/api/parking")
        self.call(event("POST", "/api/start", cookie=self.cookie, body={"fast": True}))
        self.sfn.running = []
        self.call(event("POST", "/api/reconcile", cookie=self.cookie, body={}))
        output = self.out.getvalue()
        lines = self.log_lines()
        for line in lines:
            self.assertLessEqual(set(line), base.LOG_ALLOWLIST)
        self.assertTrue(any(line.get("fast") is True for line in lines))
        self.assertTrue(any(line.get("reconcile") == "started" for line in lines))
        for secret in ("123456789012", "agent-host-parking", SNAP_ROOT, SNAP_DATA, "restore-control_app",
                       "reconcile-control_app", CYCLE_P, "America"):
            self.assertNotIn(secret, output)

    # 18
    def test_never_starts_instances_directly_with_parking(self):
        self.info_fixture()
        for state in ("pending", "running", "stopping", "stopped"):
            self.ec2.state = state
            self.call(event("POST", "/api/start", cookie=self.cookie, body={"fast": True}))
            self.call(event("POST", "/api/reconcile", cookie=self.cookie, body={}))
            self.get("/api/parking")
            self.get("/api/status")
        self.assertEqual(self.ec2.started, 0)
        self.assertNotIn("ec2.start_instances", CALLS)

    # --- scheduled start (7-11) ---------------------------------------------------------
    def put(self, body, **kwargs):
        return self.call(event("PUT", "/api/schedule", cookie=self.cookie, body=body, **kwargs))

    def future(self, seconds=3600):
        at = int(time.time()) + seconds
        return at - at % 60 + 60

    # 7
    def test_schedule_create_validates_and_uses_fixed_fields(self):
        at = self.future()
        response = self.put({"at": at, "tz": "America/Santiago"})
        self.assertEqual(response["statusCode"], 201)
        self.assertEqual(self.body(response), {"schedule": {"at": at, "tz": "America/Santiago", "fast": False}})
        kw = self.scheduler.created[0]
        stamp = datetime.fromtimestamp(at, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%S")
        self.assertEqual(kw["Name"], "start-once")
        self.assertEqual(kw["GroupName"], PARKING_ENV["SCHEDULE_GROUP"])
        self.assertEqual(kw["ScheduleExpression"], "at(%s)" % stamp)
        self.assertEqual(kw["ScheduleExpressionTimezone"], "UTC")
        self.assertEqual(kw["ActionAfterCompletion"], "DELETE")
        self.assertEqual(kw["FlexibleTimeWindow"], {"Mode": "OFF"})
        self.assertEqual(kw["State"], "ENABLED")
        self.assertEqual(kw["Target"]["Arn"], ARN)
        self.assertEqual(kw["Target"]["RoleArn"], PARKING_ENV["SCHEDULER_ROLE_ARN"])
        self.assertEqual(kw["Target"]["Input"], '{"action":"restore","requested_by":"schedule"}')
        self.assertIn("tz=America/Santiago", kw["Description"])
        self.scheduler.schedule = None
        self.scheduler.created.clear()
        self.assertEqual(self.put({"at": at, "tz": "UTC", "fast": True})["statusCode"], 201)
        self.assertEqual(
            self.scheduler.created[0]["Target"]["Input"],
            '{"action":"restore","requested_by":"schedule","volume_initialization_rate_mibps":300}')

    # 8
    def test_schedule_rejects_bad_dates(self):
        now = int(time.time())
        cases = [
            ({"at": now - 3600, "tz": "UTC"}, "at_past"),
            ({"at": now + 60, "tz": "UTC"}, "at_past"),
            ({"at": now + 8 * 86400, "tz": "UTC"}, "at_too_far"),
            ({"at": True, "tz": "UTC"}, "at_type"),
            ({"at": float(now + 3600), "tz": "UTC"}, "at_type"),
            ({"at": str(now + 3600), "tz": "UTC"}, "at_type"),
            ({"at": now + 3600, "tz": "../../etc"}, "tz"),
            ({"at": now + 3600, "tz": "$(touch x)"}, "tz"),
            ({"at": now + 3600, "tz": "UTC", "fast": "yes"}, "fast"),
            ({"at": now + 3600, "tz": "UTC", "extra": 1}, "keys"),
            ({"tz": "UTC"}, "keys"),
        ]
        for body, reason in cases:
            with self.subTest(body=body):
                response = self.put(body)
                self.assertEqual((response["statusCode"], self.body(response)),
                                 (400, {"status": "bad_request", "reason": reason}))
        self.assertEqual(self.put(None, raw_body="{not json")["statusCode"], 400)
        self.assertEqual(self.put(None, raw_body='["x"]')["statusCode"], 400)
        self.assertEqual(self.put({"at": self.future(), "tz": "UTC", "pad": "x" * 2000})["statusCode"], 400)
        self.assertFalse([c for c in CALLS if c.startswith("scheduler")])

    # 9
    def test_schedule_only_one(self):
        body = {"at": self.future(), "tz": "UTC"}
        self.assertEqual(self.put(body)["statusCode"], 201)
        response = self.put(body)
        self.assertEqual((response["statusCode"], self.body(response)), (409, {"status": "schedule_exists"}))
        self.assertEqual(len(self.scheduler.created), 1)

    def test_schedule_other_aws_errors_are_502(self):
        self.scheduler.create_schedule = lambda **kw: (_ for _ in ()).throw(client_error("AccessDeniedException"))
        response = self.put({"at": self.future(), "tz": "UTC"})
        self.assertEqual((response["statusCode"], self.body(response)), (502, {"status": "aws_error"}))

    # 10
    def test_schedule_delete_is_idempotent(self):
        def delete():
            return self.call(event("DELETE", "/api/schedule", cookie=self.cookie))

        for _ in range(2):
            response = delete()
            self.assertEqual((response["statusCode"], self.body(response)), (200, {"schedule": None}))
        self.assertEqual(self.put({"at": self.future(), "tz": "UTC"})["statusCode"], 201)
        response = delete()
        self.assertEqual((response["statusCode"], self.body(response)), (200, {"schedule": None}))
        self.assertIsNone(self.scheduler.schedule)
        self.assertEqual(self.scheduler.deleted, 1)

    # 11
    def test_schedule_csrf(self):
        body = {"at": self.future(), "tz": "UTC"}
        variants = ({"origin": "https://evil.example"}, {"x-agent-host": ""}, {"content-type": "text/plain"})
        for method in ("PUT", "DELETE"):
            for headers in variants:
                with self.subTest(method=method, headers=headers):
                    CALLS.clear()
                    ev = event(method, "/api/schedule", cookie=self.cookie, body=body, headers=headers)
                    self.assertEqual(self.call(ev)["statusCode"], 403)
                    self.assertEqual(CALLS, [])
            CALLS.clear()
            ev = event(method, "/api/schedule", cookie=self.cookie, body=body, csrf=False)
            self.assertEqual(self.call(ev)["statusCode"], 403)
            self.assertEqual(CALLS, [])
        self.assertEqual(self.call(event("PUT", "/api/schedule", body=body))["statusCode"], 401)
        self.assertEqual(self.call(event("DELETE", "/api/schedule"))["statusCode"], 401)

    def test_schedule_logs_keep_to_the_allowlist(self):
        at = self.future()
        self.put({"at": at, "tz": "America/Santiago", "fast": True})
        self.put({"at": at, "tz": "America/Santiago"})
        self.put({"at": 1, "tz": "America/Santiago"})
        self.call(event("DELETE", "/api/schedule", cookie=self.cookie))
        output = self.out.getvalue()
        lines = self.log_lines()
        for line in lines:
            self.assertLessEqual(set(line), base.LOG_ALLOWLIST)
        self.assertEqual({line["schedule"] for line in lines if "schedule" in line},
                         {"created", "exists", "invalid", "deleted"})
        for secret in ("America", str(at), "123456789012", "agent-host-parking", "start-once"):
            self.assertNotIn(secret, output)


    def test_state_since_comes_from_the_transition_reason(self):
        self.ec2.state = "stopping"
        self.ec2.tags = tag("started", 100)
        self.ec2.transition = "User initiated (%s GMT)" % (datetime.now(timezone.utc) - timedelta(seconds=30)).strftime(
            "%Y-%m-%d %H:%M:%S")
        block = self.status()
        self.assertEqual(block["step"], "stopping")
        self.assertLess(block["eta_s"], 60 + 30 + 40 + 900 + 20)
        self.assertFalse(block["stale"])
        self.ec2.state = "stopped"
        self.ec2.transition = "User initiated (%s GMT)" % (datetime.now(timezone.utc) - timedelta(seconds=900)).strftime(
            "%Y-%m-%d %H:%M:%S")
        self.assertTrue(self.status()["stale"])
        self.ec2.transition = "garbage"
        self.assertFalse(self.status()["stale"])


if __name__ == "__main__":
    unittest.main()
