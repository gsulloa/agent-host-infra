"""Behavioral tests for lambda/control with a stubbed AWS SDK.

Run directly with python3 or through tests/static/control-app.bats.
No network, no credentials, no real Lambda.
"""

import base64
import contextlib
import io
import json
import os
import sys
import time
import types
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[2]
TOKEN = "t" * 40
KEY = "k" * 40
DOMAIN = "abc.lambda-url.us-east-1.on.aws"
ENV = {
    "INSTANCE_ID": "i-test",
    "TOKEN_PARAM_NAME": "/agent-host/control/token",
    "SESSION_KEY_PARAM_NAME": "/agent-host/control/session_key",
    "DOC_STATUS": "agent-host-RemoteStatus",
    "DOC_HOLD": "agent-host-RemoteHold",
    "DOC_STOP": "agent-host-RemoteStop",
    "HOURLY_USD": "0.0816",
    "EBS_GB": "100",
    "EBS_GB_MONTH_USD": "0.08",
    "MAX_UPTIME_HOURS": "12",
    "MAX_HOLD_HOURS": "12",
    "SESSION_DAYS": "30",
    "RUNTIME_LOCAL_PORTS": "6767",
    "HOST_ALIAS": "agent-host",
    "AWS_REGION": "us-east-1",
}
PARKING_ENV = {
    "PARKING_STATE_MACHINE_ARN": "arn:aws:states:us-east-1:123456789012:stateMachine:agent-host-parking",
    "PARKING_TABLE_NAME": "agent-host-parking",
    "SCHEDULE_GROUP": "agent-host-parking",
    "SCHEDULER_ROLE_ARN": "arn:aws:iam::123456789012:role/agent-host-parking-scheduler",
    "SCHEDULE_MAX_DAYS": "7",
    "FAST_START_RATE_MIBPS": "300",
    "VOLUME_INIT_USD_PER_GIB": "",
    "SNAPSHOT_GB_MONTH_USD": "0.05",
    "READY_EMAIL": "1",
}
CALLS = []
LOG_ALLOWLIST = {
    "event", "action", "result", "http_status", "duration_ms", "source_ip",
    "request_id", "hold_seconds", "pinned", "code", "restore", "fast", "schedule", "reconcile",
}
ARN = "arn:aws:states:us-east-1:123456789012:stateMachine:agent-host-parking"
GOOD_TAG = "v=1 phase=%s progress=%s since=2026-12-26T10:00:00Z updated=2026-12-26T10:00:00Z cycle=r-1"


class ClientError(Exception):
    def __init__(self, response, operation):
        super().__init__(operation)
        self.response = response


class BotoCoreError(Exception):
    pass


def client_error(code, operation="Op"):
    return ClientError({"Error": {"Code": code}}, operation)


class FakeSSM:
    def __init__(self):
        self.params = {
            ENV["TOKEN_PARAM_NAME"]: TOKEN,
            ENV["SESSION_KEY_PARAM_NAME"]: KEY,
        }
        self.ping = "Online"
        self.ping_error = None
        self.sent = []
        self.invocations = []
        self.default_invocation = {"Status": "Success", "ResponseCode": 0, "StandardOutputContent": ""}
        self.invocation_calls = []
        self.param_calls = []

    def get_parameter(self, Name, WithDecryption):  # noqa: N803
        self.param_calls.append(Name)
        if Name not in self.params:
            raise client_error("ParameterNotFound")
        return {"Parameter": {"Value": self.params[Name]}}

    def describe_instance_information(self, Filters):  # noqa: N803
        CALLS.append("ssm.describe_instance_information")
        if self.ping_error:
            raise self.ping_error
        return {"InstanceInformationList": [{"PingStatus": self.ping}]}

    def send_command(self, InstanceIds, DocumentName, Parameters, TimeoutSeconds):  # noqa: N803
        CALLS.append("ssm.send_command")
        self.sent.append((DocumentName, Parameters, tuple(InstanceIds)))
        return {"Command": {"CommandId": f"cmd-{len(self.sent)}"}}

    def get_command_invocation(self, CommandId, InstanceId):  # noqa: N803
        self.invocation_calls.append((CommandId, InstanceId))
        item = self.invocations.pop(0) if self.invocations else self.default_invocation
        if isinstance(item, Exception):
            raise item
        return item


class FakeEC2:
    def __init__(self):
        self.state = "running"
        self.tags = []
        self.launch = datetime.now(timezone.utc) - timedelta(hours=2)
        self.started = 0
        self.stopped = []
        self.created_tags = []
        self.error = None

    def describe_instances(self, InstanceIds):  # noqa: N803
        CALLS.append("ec2.describe_instances")
        if self.error:
            raise self.error
        return {"Reservations": [{"Instances": [{
            "State": {"Name": self.state},
            "LaunchTime": self.launch,
            "Tags": self.tags,
        }]}]}

    def start_instances(self, InstanceIds):  # noqa: N803
        CALLS.append("ec2.start_instances")
        self.started += 1

    def stop_instances(self, **kwargs):
        CALLS.append("ec2.stop_instances")
        self.stopped.append(kwargs)

    def create_tags(self, Resources, Tags):  # noqa: N803
        CALLS.append("ec2.create_tags")
        self.created_tags.append((tuple(Resources), Tags))

    def delete_tags(self, **kwargs):
        raise AssertionError("delete_tags must never be called")


class FakeSFN:
    def __init__(self):
        self.running = []
        self.started = []
        self.listed = 0
        self.start_error = None
        self.list_error = None

    def list_executions(self, **kwargs):
        CALLS.append("sfn.list_executions")
        self.listed += 1
        if self.list_error:
            raise self.list_error
        return {"executions": self.running}

    def start_execution(self, **kwargs):
        CALLS.append("sfn.start_execution")
        if self.start_error:
            raise self.start_error
        self.started.append(kwargs)
        return {"executionArn": "unused"}


class FakeDynamoDB:
    """get_item/query over in-memory items in DynamoDB JSON; counts calls."""

    def __init__(self):
        self.state_item = {}
        self.history = {"history#restore": [], "history#park": []}
        self.get_calls = []
        self.query_calls = []
        self.error = None

    def get_item(self, **kwargs):
        CALLS.append("dynamodb.get_item")
        self.get_calls.append(kwargs)
        if self.error:
            raise self.error
        assert kwargs["Key"] == {"pk": {"S": "state"}, "sk": {"S": "current"}}
        return {"Item": self.state_item} if self.state_item else {}

    def query(self, **kwargs):
        CALLS.append("dynamodb.query")
        self.query_calls.append(kwargs)
        if self.error:
            raise self.error
        assert kwargs["KeyConditionExpression"] == "pk = :pk"
        pk = kwargs["ExpressionAttributeValues"][":pk"]["S"]
        assert pk in self.history, pk
        return {"Items": list(self.history[pk])[: kwargs.get("Limit", 10)]}


class FakeScheduler:
    def __init__(self):
        self.schedule = None
        self.created = []
        self.deleted = 0
        self.get_error = None

    def create_schedule(self, **kwargs):
        CALLS.append("scheduler.create_schedule")
        if self.schedule is not None:
            raise client_error("ConflictException")
        self.schedule = kwargs
        self.created.append(kwargs)

    def get_schedule(self, **kwargs):
        CALLS.append("scheduler.get_schedule")
        if self.get_error:
            raise self.get_error
        if self.schedule is None:
            raise client_error("ResourceNotFoundException")
        return {"GroupName": self.schedule["GroupName"], "Name": self.schedule["Name"],
                "ScheduleExpression": self.schedule["ScheduleExpression"],
                "ScheduleExpressionTimezone": self.schedule["ScheduleExpressionTimezone"],
                "Description": self.schedule["Description"], "Target": self.schedule["Target"]}

    def delete_schedule(self, **kwargs):
        CALLS.append("scheduler.delete_schedule")
        if self.schedule is None:
            raise client_error("ResourceNotFoundException")
        self.schedule = None
        self.deleted += 1


FAKES = {}


def fake_client(name, region_name=None):
    CALLS.append(f"client:{name}")
    return FAKES[name]


def load_modules():
    boto3 = types.ModuleType("boto3")
    boto3.client = fake_client
    botocore = types.ModuleType("botocore")
    exceptions = types.ModuleType("botocore.exceptions")
    exceptions.BotoCoreError = BotoCoreError
    exceptions.ClientError = ClientError
    botocore.exceptions = exceptions
    sys.modules["boto3"] = boto3
    sys.modules["botocore"] = botocore
    sys.modules["botocore.exceptions"] = exceptions
    os.environ.update(ENV)
    sys.path.insert(0, str(ROOT / "lambda" / "control"))
    import app
    import auth
    import ops
    return app, auth, ops


app, auth, ops = load_modules()


def event(method, path, cookie=None, body=None, headers=None, csrf=True, raw_body=None):
    hdrs = {}
    if csrf and method in ("POST", "PUT", "DELETE"):
        hdrs = {
            "origin": "https://" + DOMAIN,
            "content-type": "application/json",
            "x-agent-host": "1",
        }
    hdrs.update(headers or {})
    ev = {
        "rawPath": path,
        "headers": hdrs,
        "requestContext": {
            "domainName": DOMAIN,
            "requestId": "req-1",
            "http": {"method": method, "sourceIp": "203.0.113.9"},
        },
        "isBase64Encoded": False,
        "body": raw_body if raw_body is not None else (json.dumps(body) if body is not None else ""),
    }
    if cookie:
        ev["cookies"] = [cookie]
    return ev


def good_cookie(now=None, days=30):
    return auth.issue_cookie(KEY, now or int(time.time()), days).split(";")[0]


HOST_OUT = {
    "v": 1, "now": 1700000000, "boot_time": 1699995000, "health": "healthy",
    "state": {"idle_seconds": 600, "decision": "keep", "reason": "active", "hold_until": 0,
              "pinned": False, "uptime_seconds": 5000, "updated_at": 1699999990,
              "runtime": "x", "runtime_signals": {"secret": "s"}},
    "hold_until": 0,
    "limits": {"idle_limit_min": 30, "boot_grace_min": 15, "warn_min": 5, "max_uptime_hours": 12},
    "secret": "leak",
}


class ControlTest(unittest.TestCase):
    def setUp(self):
        CALLS.clear()
        FAKES["ssm"] = FakeSSM()
        FAKES["ec2"] = FakeEC2()
        FAKES["stepfunctions"] = FakeSFN()
        FAKES["dynamodb"] = FakeDynamoDB()
        FAKES["scheduler"] = FakeScheduler()
        for name in PARKING_ENV:
            os.environ.pop(name, None)
        ops.gmtime = lambda: time.gmtime(0)
        ops.token_hex = lambda n: "ab12"
        ops.reset()
        auth.clear_cache()
        self.clock = [1000.0]
        self.sleeps = []
        auth.monotonic = lambda: self.clock[0]
        auth._sleep = self.sleeps.append
        ops.monotonic = lambda: self.clock[0]
        ops.sleep = lambda s: (self.sleeps.append(s), self.clock.__setitem__(0, self.clock[0] + s))
        app._host_cache["at"] = None
        for key, value in ENV.items():
            os.environ[key] = value
        self.out = io.StringIO()

    @property
    def ssm(self):
        return FAKES["ssm"]

    @property
    def ec2(self):
        return FAKES["ec2"]

    def call(self, ev):
        with contextlib.redirect_stdout(self.out):
            return app.handler(ev, None)

    def body(self, response):
        return json.loads(response["body"]) if response["body"] else None

    def aws_calls(self):
        return [c for c in CALLS if not c.startswith("client:ssm") or False]

    def set_host_output(self, **overrides):
        data = json.loads(json.dumps(HOST_OUT))
        data.update(overrides)
        self.ssm.default_invocation = {
            "Status": "Success", "ResponseCode": 0, "StandardOutputContent": json.dumps(data) + "\n",
        }

    # 1
    def test_protected_routes_without_cookie_never_touch_aws(self):
        routes = [
            ("GET", "/api/status"), ("GET", "/api/host"), ("POST", "/api/start"),
            ("POST", "/api/stop"), ("POST", "/api/hold"), ("PUT", "/api/pin"),
            ("GET", "/api/connect"),
        ]
        for method, path in routes:
            response = self.call(event(method, path, body={}))
            self.assertEqual(response["statusCode"], 401, path)
        self.assertEqual(CALLS, [])

    # 2
    def test_bad_cookies_are_rejected_without_ec2_or_sendcommand(self):
        now = int(time.time())
        good = good_cookie().split("=", 1)[1]
        sig = good.split(".")[2]
        bad = [
            good[:-2] + ("AA" if not good.endswith("AA") else "BB"),
            auth.issue_cookie(KEY, now - 40 * 86400, 30).split(";")[0].split("=", 1)[1],
            f"v2.{now + 1000}.{sig}",
            f"v1.abc.{sig}",
            f"v1.{now + 90 * 86400}.{sig}",
            "garbage",
        ]
        for value in bad:
            response = self.call(event("GET", "/api/status", cookie=f"__Host-ahs={value}"))
            self.assertEqual(response["statusCode"], 401, value)
        self.assertNotIn("ec2.describe_instances", CALLS)
        self.assertNotIn("ssm.send_command", CALLS)
        self.assertNotIn("client:ec2", CALLS)

    # 3
    def test_login_issues_a_working_cookie(self):
        response = self.call(event("POST", "/api/session", body={"token": TOKEN}))
        self.assertEqual(response["statusCode"], 204)
        cookie = response["cookies"][0]
        self.assertTrue(cookie.startswith("__Host-ahs=v1."))
        for part in ("Path=/", "Secure", "HttpOnly", "SameSite=Strict", "Max-Age=2592000"):
            self.assertIn(part, cookie)
        status = self.call(event("GET", "/api/status", cookie=cookie.split(";")[0]))
        self.assertEqual(status["statusCode"], 200)

    # 4
    def test_wrong_token_waits_and_logs_auth_failed(self):
        response = self.call(event("POST", "/api/session", body={"token": "x" * 40}))
        self.assertEqual(response["statusCode"], 401)
        self.assertIn(0.3, self.sleeps)
        self.assertIn('"event":"auth_failed"', self.out.getvalue())

    # 4b
    def test_server_does_not_trim_the_presented_token(self):
        for presented in (TOKEN + "\n", " " + TOKEN, TOKEN + " "):
            response = self.call(event("POST", "/api/session", body={"token": presented}))
            self.assertEqual(response["statusCode"], 401)
            self.assertNotIn("cookies", response)

    # 5
    def test_placeholder_or_short_secrets_always_fail_closed(self):
        for value in ("REPLACE_ME", "", "s" * 31):
            auth.clear_cache()
            self.ssm.params[ENV["TOKEN_PARAM_NAME"]] = value
            for presented in (value or "x", "REPLACE_ME", TOKEN):
                response = self.call(event("POST", "/api/session", body={"token": presented}))
                self.assertEqual(response["statusCode"], 401)
                self.assertNotIn("cookies", response)
        self.assertIn('"event":"misconfigured"', self.out.getvalue())
        auth.clear_cache()
        self.ssm.params[ENV["TOKEN_PARAM_NAME"]] = TOKEN
        self.ssm.params[ENV["SESSION_KEY_PARAM_NAME"]] = "REPLACE_ME"
        response = self.call(event("GET", "/api/status", cookie=good_cookie()))
        self.assertEqual(response["statusCode"], 401)
        self.assertNotIn("ec2.describe_instances", CALLS)

    # 6
    def test_csrf_is_enforced_on_every_mutating_method(self):
        variants = [
            {"origin": None},
            {"origin": "https://evil.example"},
            {"x-agent-host": None},
            {"content-type": "text/plain"},
        ]
        routes = [
            ("POST", "/api/session"), ("DELETE", "/api/session"), ("POST", "/api/start"),
            ("POST", "/api/stop"), ("POST", "/api/hold"), ("PUT", "/api/pin"),
        ]
        for method, path in routes:
            for variant in variants:
                ev = event(method, path, cookie=good_cookie(), body={"token": TOKEN})
                for name, value in variant.items():
                    if value is None:
                        ev["headers"].pop(name)
                    else:
                        ev["headers"][name] = value
                response = self.call(ev)
                self.assertEqual(response["statusCode"], 403, (method, path, variant))
        self.assertEqual(CALLS, [])

    # 7
    def test_method_and_route_errors(self):
        self.assertEqual(self.call(event("PATCH", "/api/status"))["statusCode"], 405)
        self.assertEqual(self.call(event("POST", "/", body={}))["statusCode"], 405)
        for path in ("/etc/passwd", "/../app.py", "/icons/x.png", "/api/unknown", "/app.py"):
            self.assertEqual(self.call(event("GET", path))["statusCode"], 404, path)

    # 8
    def test_missing_env_is_misconfigured_for_api_only(self):
        del os.environ["DOC_STOP"]
        response = self.call(event("GET", "/api/status", cookie=good_cookie()))
        self.assertEqual(response["statusCode"], 500)
        self.assertEqual(self.body(response), {"status": "misconfigured"})
        self.assertEqual(self.call(event("GET", "/"))["statusCode"], 200)

    # 9
    def test_start(self):
        c = good_cookie()
        self.ec2.state = "stopped"
        response = self.call(event("POST", "/api/start", cookie=c))
        self.assertEqual((response["statusCode"], self.body(response)), (202, {"state": "pending"}))
        self.assertEqual(self.ec2.started, 1)
        self.ec2.state = "running"
        response = self.call(event("POST", "/api/start", cookie=c))
        self.assertEqual(response["statusCode"], 200)
        self.assertEqual(self.ec2.started, 1)
        self.ec2.state = "stopping"
        self.assertEqual(self.call(event("POST", "/api/start", cookie=c))["statusCode"], 409)
        self.assertEqual(self.ec2.started, 1)

    # --- volume parking (#61) ---------------------------------------------------

    def parking(self):
        os.environ.update(PARKING_ENV)
        os.environ["PARKING_STATE_MACHINE_ARN"] = ARN

    @property
    def sfn(self):
        return FAKES["stepfunctions"]

    def test_parking_start_from_stopped_and_stopping(self):
        self.parking()
        c = good_cookie()
        for state in ("stopped", "stopping"):
            self.sfn.started.clear()
            self.ec2.state = state
            response = self.call(event("POST", "/api/start", cookie=c))
            self.assertEqual(response["statusCode"], 202)
            self.assertEqual(
                self.body(response),
                {"state": state, "phase": "restore:requested", "restore": "started", "fast": False},
            )
            self.assertEqual(
                self.sfn.started,
                [{
                    "stateMachineArn": ARN,
                    "name": "restore-control_app-19700101T000000Z-ab12",
                    "input": '{"action":"restore","requested_by":"control_app"}',
                }],
            )
        self.assertEqual(self.ec2.started, 0)

    def test_parking_start_running_or_pending(self):
        self.parking()
        c = good_cookie()
        for state in ("running", "pending"):
            self.ec2.state = state
            response = self.call(event("POST", "/api/start", cookie=c))
            self.assertEqual((response["statusCode"], self.body(response)), (200, {"state": state}))
        self.assertEqual(self.sfn.listed, 0)
        self.assertEqual(self.sfn.started, [])
        self.assertEqual(self.ec2.started, 0)

    def test_parking_start_in_progress(self):
        self.parking()
        c = good_cookie()
        self.ec2.state = "stopped"
        self.sfn.running = [{"name": "restore-cli-x"}]
        response = self.call(event("POST", "/api/start", cookie=c))
        self.assertEqual(self.body(response), {"state": "stopped", "phase": "restore:requested", "restore": "in_progress", "fast": False})
        self.ec2.tags = [{"Key": "DataState", "Value": GOOD_TAG % ("restore:creating", 10)}]
        response = self.call(event("POST", "/api/start", cookie=c))
        self.assertEqual(self.body(response)["phase"], "restore:creating")
        self.assertEqual(self.sfn.started, [])
        self.sfn.running = [{"name": "park-x"}]
        self.assertEqual(self.body(self.call(event("POST", "/api/start", cookie=c)))["restore"], "started")
        self.sfn.running = []
        self.sfn.start_error = client_error("ExecutionAlreadyExists", "StartExecution")
        self.assertEqual(self.body(self.call(event("POST", "/api/start", cookie=c)))["restore"], "in_progress")

    def test_parking_start_in_progress_does_not_claim_fast(self):
        self.parking()
        c = good_cookie()
        self.ec2.state = "stopped"
        self.sfn.running = [{"name": "restore-cli-x"}]
        response = self.call(event("POST", "/api/start", cookie=c, body={"fast": True}))
        self.assertEqual(self.body(response)["restore"], "in_progress")
        self.assertIs(self.body(response)["fast"], False)
        self.sfn.running = []
        response = self.call(event("POST", "/api/start", cookie=c, body={"fast": True}))
        self.assertEqual(self.body(response)["restore"], "started")
        self.assertIs(self.body(response)["fast"], True)

    def test_parking_start_other_states_409(self):
        self.parking()
        c = good_cookie()
        for state in ("shutting-down", "terminated", "unknown"):
            self.ec2.state = state
            self.assertEqual(self.call(event("POST", "/api/start", cookie=c))["statusCode"], 409)
        self.assertEqual(self.sfn.started, [])
        self.assertEqual(self.ec2.started, 0)

    def test_parking_aws_errors_are_reported_without_a_direct_start(self):
        self.parking()
        c = good_cookie()
        self.ec2.state = "stopped"
        self.sfn.list_error = client_error("AccessDeniedException", "ListExecutions")
        response = self.call(event("POST", "/api/start", cookie=c))
        self.assertGreaterEqual(response["statusCode"], 500)
        self.assertEqual(self.ec2.started, 0)

    def test_parking_start_execution_failure_does_not_start_directly(self):
        self.parking()
        c = good_cookie()
        self.ec2.state = "stopped"
        self.sfn.start_error = client_error("AccessDeniedException", "StartExecution")
        response = self.call(event("POST", "/api/start", cookie=c))
        self.assertGreaterEqual(response["statusCode"], 500)
        self.assertIn("sfn.start_execution", CALLS)
        self.assertNotIn("ec2.start_instances", CALLS)
        self.assertEqual(self.ec2.started, 0)

    def test_parking_invalid_arn_is_misconfigured(self):
        os.environ["PARKING_STATE_MACHINE_ARN"] = "arn:aws:states:us-east-1:123456789012:execution:agent-host-parking:x"
        response = self.call(event("POST", "/api/start", cookie=good_cookie()))
        self.assertEqual(response["statusCode"], 500)
        self.assertEqual(self.body(response), {"status": "misconfigured"})
        self.assertNotIn("sfn.start_execution", CALLS)

    def test_parking_status_keeps_the_basic_keys(self):
        self.parking()
        c = good_cookie()
        self.ec2.state = "stopped"
        self.ec2.tags = [{"Key": "DataState", "Value": GOOD_TAG % ("parked", 100)}]
        body = self.body(self.call(event("GET", "/api/status", cookie=c)))
        self.assertEqual((body["volume_parking"]["phase"], body["volume_parking"]["progress"]), ("parked", 100))
        self.assertEqual(body["volume_parking"]["step"], "parked")
        for bad in ("v=2 phase=parked", "v=1 phase=$(touch x) progress=1", "<script>", "v=1 phase=PARKED"):
            self.ec2.tags = [{"Key": "DataState", "Value": bad}]
            body = self.body(self.call(event("GET", "/api/status", cookie=c)))
            self.assertEqual((body["volume_parking"]["phase"], body["volume_parking"]["progress"]), (None, None))
            self.assertEqual(body["volume_parking"]["step"], "legacy")

    def test_legacy_status_has_no_volume_parking_key(self):
        self.ec2.tags = [{"Key": "DataState", "Value": GOOD_TAG % ("parked", 100)}]
        body = self.body(self.call(event("GET", "/api/status", cookie=good_cookie())))
        self.assertNotIn("volume_parking", body)

    def test_parking_start_logs_only_allowlisted_fields(self):
        self.parking()
        self.ec2.state = "stopped"
        self.call(event("POST", "/api/start", cookie=good_cookie()))
        output = self.out.getvalue()
        lines = [json.loads(line) for line in output.strip().splitlines()]
        self.assertTrue(any(line.get("restore") == "started" for line in lines))
        for line in lines:
            self.assertLessEqual(set(line), LOG_ALLOWLIST)
        self.assertNotIn("stateMachine", output)
        self.assertNotIn("restore-control_app", output)
        self.assertNotIn("123456789012", output)

    def test_parking_never_starts_instances_directly(self):
        self.parking()
        c = good_cookie()
        for state in ("pending", "running", "shutting-down", "terminated", "stopping", "stopped", "unknown"):
            self.ec2.state = state
            self.call(event("POST", "/api/start", cookie=c))
        self.assertEqual(self.ec2.started, 0)
        self.assertNotIn("ec2.start_instances", CALLS)

    # 10
    def test_stop(self):
        c = good_cookie()
        response = self.call(event("POST", "/api/stop", cookie=c, body={}))
        self.assertEqual(response["statusCode"], 202)
        self.assertEqual(self.body(response)["mode"], "graceful")
        self.assertEqual(self.ssm.sent[-1][0], ENV["DOC_STOP"])
        self.assertEqual(self.ec2.stopped, [])
        self.ssm.ping = "ConnectionLost"
        response = self.call(event("POST", "/api/stop", cookie=c, body={"force": False}))
        self.assertEqual(response["statusCode"], 409)
        self.assertEqual(self.body(response), {"status": "ssm_offline", "hint": "force"})
        response = self.call(event("POST", "/api/stop", cookie=c, body={"force": True}))
        self.assertEqual(response["statusCode"], 202)
        self.assertEqual(self.ec2.stopped, [{"InstanceIds": ["i-test"]}])
        self.assertEqual(self.call(event("POST", "/api/stop", cookie=c, body={"force": "yes"}))["statusCode"], 400)
        self.ec2.state = "stopped"
        self.assertEqual(self.call(event("POST", "/api/stop", cookie=c, body={}))["statusCode"], 200)
        self.assertEqual(len(self.ec2.stopped), 1)

    # 11
    def test_hold(self):
        c = good_cookie()
        for bad in (-1, 1.5, "3600", True, "1;rm -rf /", 43201):
            response = self.call(event("POST", "/api/hold", cookie=c, body={"seconds": bad}))
            self.assertEqual(response["statusCode"], 400, bad)
        self.assertEqual(self.ssm.sent, [])
        self.ssm.default_invocation = {
            "Status": "Success", "ResponseCode": 0, "StandardOutputContent": '{"hold_until":1700003600}\n',
        }
        response = self.call(event("POST", "/api/hold", cookie=c, body={"seconds": 3600}))
        self.assertEqual((response["statusCode"], self.body(response)), (200, {"hold_until": 1700003600}))
        self.assertEqual(self.ssm.sent[-1][:2], (ENV["DOC_HOLD"], {"seconds": ["3600"]}))
        self.call(event("POST", "/api/hold", cookie=c, body={"seconds": 0}))
        self.assertEqual(self.ssm.sent[-1][1], {"seconds": ["0"]})
        self.ssm.default_invocation = {"Status": "InProgress", "ResponseCode": -1, "StandardOutputContent": ""}
        response = self.call(event("POST", "/api/hold", cookie=c, body={"seconds": 60}))
        self.assertEqual(response["statusCode"], 504)
        self.ssm.default_invocation = {"Status": "Failed", "ResponseCode": 127, "StandardOutputContent": ""}
        response = self.call(event("POST", "/api/hold", cookie=c, body={"seconds": 60}))
        self.assertEqual((response["statusCode"], self.body(response)), (409, {"status": "update_pending"}))

    # 12
    def test_pin(self):
        c = good_cookie()
        self.call(event("PUT", "/api/pin", cookie=c, body={"pinned": True}))
        self.assertEqual(self.ec2.created_tags[-1][1], [{"Key": "IdleShutdown", "Value": "disabled"}])
        self.call(event("PUT", "/api/pin", cookie=c, body={"pinned": False}))
        self.assertEqual(self.ec2.created_tags[-1][1], [{"Key": "IdleShutdown", "Value": "enabled"}])
        self.assertEqual(self.call(event("PUT", "/api/pin", cookie=c, body={"pinned": "on"}))["statusCode"], 400)
        self.assertEqual(len(self.ec2.created_tags), 2)

    # 13
    def test_host_probe(self):
        c = good_cookie()
        self.ssm.invocations = [client_error("InvocationDoesNotExist")]
        self.set_host_output()
        response = self.call(event("GET", "/api/host", cookie=c))
        self.assertEqual(response["statusCode"], 200)
        body = self.body(response)
        self.assertEqual({cid for cid, _ in self.ssm.invocation_calls}, {"cmd-1"})
        self.assertEqual(len(self.ssm.invocation_calls), 2)
        self.assertNotIn("secret", json.dumps(body))
        self.assertEqual(body["health"], "healthy")
        # elapsed = 10, idle = 610, limit = 1800 -> 1190; max uptime 43200-5000
        self.assertEqual(body["idle"]["seconds"], 610)
        self.assertEqual(body["idle"]["remaining_seconds"], 1190)
        self.assertEqual(body["max_uptime_remaining_seconds"], 38200)
        self.assertEqual(body["shutdown_estimate_seconds"], 1190)
        sent = len(self.ssm.sent)
        self.call(event("GET", "/api/host", cookie=c))
        self.assertEqual(len(self.ssm.sent), sent)
        # pinned from the tag nulls both countdowns
        app._host_cache["at"] = None
        self.ec2.tags = [{"Key": "IdleShutdown", "Value": "disabled"}]
        body = self.body(self.call(event("GET", "/api/host", cookie=c)))
        self.assertIsNone(body["idle"]["remaining_seconds"])
        self.assertIsNone(body["max_uptime_remaining_seconds"])
        self.assertIsNone(body["shutdown_estimate_seconds"])

    def test_host_probe_failures(self):
        c = good_cookie()
        self.ssm.default_invocation = {"Status": "InProgress", "ResponseCode": -1, "StandardOutputContent": ""}
        self.assertEqual(self.call(event("GET", "/api/host", cookie=c))["statusCode"], 504)
        self.ssm.default_invocation = {"Status": "Failed", "ResponseCode": 127, "StandardOutputContent": ""}
        response = self.call(event("GET", "/api/host", cookie=c))
        self.assertEqual(self.body(response), {"health": "update_pending"})
        self.ssm.default_invocation = {"Status": "Success", "ResponseCode": 0, "StandardOutputContent": "not json"}
        self.assertEqual(self.call(event("GET", "/api/host", cookie=c))["statusCode"], 502)
        self.ssm.ping = "ConnectionLost"
        self.assertEqual(self.call(event("GET", "/api/host", cookie=c))["statusCode"], 409)
        self.ssm.ping = "Online"
        self.ec2.state = "stopped"
        self.assertEqual(self.call(event("GET", "/api/host", cookie=c))["statusCode"], 409)

    def test_host_remaining_uses_hold_and_boot_grace(self):
        c = good_cookie()
        self.set_host_output(hold_until=1700003000)
        body = self.body(self.call(event("GET", "/api/host", cookie=c)))
        self.assertEqual(body["idle"]["remaining_seconds"], 3000 + 1800)

    def test_host_ignores_state_from_previous_boot(self):
        c = good_cookie()
        old = dict(HOST_OUT["state"], updated_at=1699000000, idle_seconds=28761,
                   reason="idle", decision="shutdown", pinned=True)
        self.set_host_output(boot_time=1699999520, state=old)
        body = self.body(self.call(event("GET", "/api/host", cookie=c)))
        self.assertEqual(body["idle"]["seconds"], 480)
        self.assertEqual(body["idle"]["remaining_seconds"], 1320)
        self.assertIsNone(body["idle"]["reason"])
        self.assertIsNone(body["idle"]["updated_at"])
        self.assertEqual(body["max_uptime_remaining_seconds"], 43200 - 480)
        self.assertEqual(body["shutdown_estimate_seconds"], 1320)

    # 14
    def test_status_phases_and_costs(self):
        c = good_cookie()
        cases = [
            ("pending", "Online", "starting"),
            ("running", "Inactive", "booting"),
            ("running", "Online", "runtime_starting"),
            ("stopping", "Online", "stopping"),
            ("stopped", "Online", "stopped"),
            ("terminated", "Online", "unknown"),
        ]
        for state, ping, phase in cases:
            self.ec2.state = state
            self.ssm.ping = ping
            body = self.body(self.call(event("GET", "/api/status", cookie=c)))
            self.assertEqual(body["phase"], phase, state)
        self.ec2.state = "running"
        self.ec2.tags = [{"Key": "IdleShutdown", "Value": "disabled"}]
        body = self.body(self.call(event("GET", "/api/status", cookie=c)))
        self.assertTrue(body["pinned"])
        self.assertEqual(body["cost"]["model"], "always_on")
        self.assertEqual(body["cost"]["ebs_monthly_usd_estimate"], 8.0)
        self.assertEqual(body["cost"]["pin_daily_usd"], 1.96)
        self.assertAlmostEqual(body["cost"]["session_usd"], 0.1632, places=2)
        self.assertEqual(body["limits"], {"max_uptime_hours": 12.0, "max_hold_hours": 12})
        self.ssm.ping_error = client_error("AccessDenied")
        body = self.body(self.call(event("GET", "/api/status", cookie=c)))
        self.assertEqual(body["ssm"]["ping"], "unknown")
        self.ec2.error = client_error("UnauthorizedOperation")
        self.assertEqual(self.call(event("GET", "/api/status", cookie=c))["statusCode"], 502)

    # 15
    def test_connect(self):
        body = self.body(self.call(event("GET", "/api/connect", cookie=good_cookie())))
        text = json.dumps(body)
        self.assertIn("i-test", text)
        self.assertIn("us-east-1", text)
        self.assertIn("6767", text)
        self.assertNotIn("pair", text)

    # 16
    def test_logs_never_contain_secrets_and_keep_to_the_allowlist(self):
        login = self.call(event("POST", "/api/session", body={"token": TOKEN}))
        cookie_value = login["cookies"][0].split(";")[0].split("=", 1)[1]
        self.call(event("POST", "/api/session", body={"token": "wrong-token-value"}))
        self.call(event("POST", "/api/hold", cookie=login["cookies"][0].split(";")[0], body={"seconds": 60}))
        output = self.out.getvalue()
        for secret in (TOKEN, KEY, cookie_value, "wrong-token-value", "Origin", "origin"):
            self.assertNotIn(secret, output)
        lines = output.strip().splitlines()
        self.assertGreater(len(lines), 3)
        for line in lines:
            self.assertLessEqual(set(json.loads(line)), LOG_ALLOWLIST)
        self.assertEqual(app.log.__name__, "log")
        with contextlib.redirect_stdout(self.out):
            app.log(event="x", cookie="nope", token="nope")
        self.assertNotIn("nope", self.out.getvalue())

    # 17
    def test_secret_cache_ttl(self):
        c = good_cookie()
        self.call(event("GET", "/api/status", cookie=c))
        self.call(event("GET", "/api/status", cookie=c))
        self.assertEqual(self.ssm.param_calls.count(ENV["SESSION_KEY_PARAM_NAME"]), 1)
        self.clock[0] += 301
        self.call(event("GET", "/api/status", cookie=c))
        self.assertEqual(self.ssm.param_calls.count(ENV["SESSION_KEY_PARAM_NAME"]), 2)

    # 18
    def test_static_and_security_headers(self):
        index = self.call(event("GET", "/"))
        self.assertEqual(index["statusCode"], 200)
        self.assertTrue(index["headers"]["content-type"].startswith("text/html"))
        sw = self.call(event("GET", "/sw.js"))
        self.assertEqual(sw["headers"]["cache-control"], "no-cache")
        icon = self.call(event("GET", "/icons/icon-192.png"))
        self.assertTrue(icon["isBase64Encoded"])
        self.assertEqual(base64.b64decode(icon["body"])[:8], b"\x89PNG\r\n\x1a\n")
        responses = [index, sw, icon,
                     self.call(event("GET", "/api/status")),
                     self.call(event("GET", "/nope")),
                     self.call(event("POST", "/api/session", body={"token": TOKEN}))]
        for response in responses:
            headers = response["headers"]
            for name in app.SECURITY_HEADERS:
                self.assertIn(name, headers)
            self.assertFalse([h for h in headers if h.startswith("access-control-")])
        self.assertEqual(responses[3]["headers"]["cache-control"], "no-store")
        self.assertEqual(responses[3]["headers"]["content-type"], "application/json")

    def test_all_static_files_are_present_and_versions_match(self):
        for path in app._STATIC_FILES:
            self.assertIn(path, app.STATIC, path)
        sw = (ROOT / "lambda/control/static/sw.js").read_text()
        self.assertIn(f'const CACHE = "ah-v{app.APP_VERSION}";', sw)

    def test_logout_expires_cookie_without_session(self):
        response = self.call(event("DELETE", "/api/session"))
        self.assertEqual(response["statusCode"], 204)
        self.assertIn("Max-Age=0", response["cookies"][0])
        self.assertEqual(CALLS, [])

    def test_body_limits(self):
        c = good_cookie()
        big = json.dumps({"force": False, "pad": "x" * 2000})
        self.assertEqual(self.call(event("POST", "/api/stop", cookie=c, raw_body=big))["statusCode"], 400)
        self.assertEqual(self.call(event("POST", "/api/stop", cookie=c, raw_body="[1]"))["statusCode"], 400)
        self.assertEqual(self.call(event("POST", "/api/stop", cookie=c, raw_body="{"))["statusCode"], 400)

    def test_ssm_error_on_secret_is_unauthorized(self):
        del self.ssm.params[ENV["SESSION_KEY_PARAM_NAME"]]
        response = self.call(event("GET", "/api/status", cookie=good_cookie()))
        self.assertEqual(response["statusCode"], 401)
        self.assertIn('"event":"aws_error"', self.out.getvalue())
        self.assertIn('"code":"ParameterNotFound"', self.out.getvalue())

    def test_pin_invalidates_the_host_cache(self):
        c = good_cookie()
        self.set_host_output()
        self.call(event("GET", "/api/host", cookie=c))
        self.assertIsNotNone(app._host_cache["at"])
        self.call(event("PUT", "/api/pin", cookie=c, body={"pinned": True}))
        self.assertIsNone(app._host_cache["at"])

    def test_wait_result_deadline_follows_the_real_clock(self):
        # Each poll takes 3 s of wall clock on top of the sleeps.
        original = self.ssm.get_command_invocation

        def slow(CommandId, InstanceId):  # noqa: N803
            self.clock[0] += 3
            return original(CommandId, InstanceId)

        self.ssm.get_command_invocation = slow
        self.ssm.default_invocation = {"Status": "InProgress", "ResponseCode": -1, "StandardOutputContent": ""}
        self.assertIsNone(ops.wait_result("cmd-1", deadline_s=10))
        self.assertLessEqual(len(self.ssm.invocation_calls), 4)

    def test_secret_usable_strips_before_measuring(self):
        self.assertFalse(auth.secret_usable("x" * 20 + " " * 20))
        self.assertTrue(auth.secret_usable("x" * 32))
        self.assertFalse(auth.secret_usable(None))

    def test_ops_refuses_unknown_documents(self):
        with self.assertRaises(AssertionError):
            ops.send("AWS-RunShellScript")


if __name__ == "__main__":
    unittest.main()
