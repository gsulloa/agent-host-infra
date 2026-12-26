"""Static/behavioral test for lambda/start.py with a stubbed AWS SDK.

Run directly with python3 or through tests/static/remote-start.bats.
No network, no credentials, no real Lambda.
"""

import contextlib
import importlib.util
import io
import json
import os
import sys
import time
import types
import unittest
from pathlib import Path

TOKEN = "t" * 40  # >= 32 characters, clearly fictitious
SSM = {"value": TOKEN, "error": None}
CALLS = []
CLIENT_ERROR = None
EC2 = {"state": "running", "tags": []}
SFN = {"running": [], "start_error": None, "list_error": None}
ARN = "arn:aws:states:us-east-1:123456789012:stateMachine:agent-host-parking"


class FakeSSM:
    def get_parameter(self, Name, WithDecryption):  # noqa: N803 - boto3 shape
        CALLS.append(("ssm.get_parameter", Name, WithDecryption))
        if SSM["error"] is not None:
            raise SSM["error"]
        return {"Parameter": {"Value": SSM["value"]}}


class FakeEC2:
    def start_instances(self, InstanceIds):  # noqa: N803 - boto3 shape
        CALLS.append(("ec2.start_instances", tuple(InstanceIds)))

    def describe_instances(self, InstanceIds):  # noqa: N803 - boto3 shape
        CALLS.append(("ec2.describe_instances", tuple(InstanceIds)))
        instance = {"State": {"Name": EC2["state"]}}
        if EC2["tags"] is not None:
            instance["Tags"] = EC2["tags"]
        return {"Reservations": [{"Instances": [instance]}]}


class FakeSFN:
    def list_executions(self, **kwargs):
        CALLS.append(("sfn.list_executions", kwargs))
        if SFN["list_error"] is not None:
            raise SFN["list_error"]
        return {"executions": SFN["running"]}

    def start_execution(self, **kwargs):
        CALLS.append(("sfn.start_execution", kwargs))
        if SFN["start_error"] is not None:
            raise SFN["start_error"]
        return {"executionArn": "unused"}


def fake_client(name, region_name=None):
    CALLS.append(("client", name, region_name))
    if name == "ssm":
        return FakeSSM()
    return FakeSFN() if name == "stepfunctions" else FakeEC2()


def load_handler():
    os.environ["INSTANCE_ID"] = "i-test"
    os.environ["TOKEN_PARAM_NAME"] = "/agent-host/remote-start/token"
    os.environ["AWS_REGION"] = "us-east-1"

    boto3 = types.ModuleType("boto3")
    boto3.client = fake_client
    botocore = types.ModuleType("botocore")
    exceptions = types.ModuleType("botocore.exceptions")

    class BotoCoreError(Exception):
        pass

    class ClientError(Exception):
        def __init__(self, message="", response=None):
            super().__init__(message)
            self.response = response or {}

    global CLIENT_ERROR
    CLIENT_ERROR = ClientError
    exceptions.BotoCoreError = BotoCoreError
    exceptions.ClientError = ClientError
    botocore.exceptions = exceptions
    sys.modules["boto3"] = boto3
    sys.modules["botocore"] = botocore
    sys.modules["botocore.exceptions"] = exceptions

    path = Path(__file__).resolve().parents[2] / "lambda" / "start.py"
    spec = importlib.util.spec_from_file_location("agent_host_start", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def event(method="POST", authorization=None):
    headers = {} if authorization is None else {"Authorization": authorization}
    return {
        "requestContext": {"http": {"method": method}},
        "headers": headers,
    }


class StartHandlerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_handler()

    def setUp(self):
        CALLS.clear()
        SSM.update(value=TOKEN, error=None)
        EC2.update(state="running", tags=[])
        SFN.update(running=[], start_error=None, list_error=None)
        os.environ.pop("PARKING_STATE_MACHINE_ARN", None)
        self.module.gmtime = lambda: time.gmtime(0)
        self.module.token_hex = lambda n: "ab12"
        self.module._clear_token_cache()
        self.now = [1000.0]
        self.module.monotonic = lambda: self.now[0]
        self.out = io.StringIO()
        redirect = contextlib.redirect_stdout(self.out)
        redirect.__enter__()
        self.addCleanup(redirect.__exit__, None, None, None)

    def call(self, method, authorization=None):
        return self.module.handler(event(method, authorization), None)

    def names(self):
        return [call[0] for call in CALLS]

    def body(self, response):
        return json.loads(response["body"])

    def test_missing_bearer_is_401_and_never_calls_ec2(self):
        response = self.module.handler(event("POST"), None)
        self.assertEqual(response["statusCode"], 401)
        self.assertEqual(self.body(response)["status"], "unauthorized")
        self.assertNotIn("ec2.start_instances", [call[0] for call in CALLS])
        self.assertNotIn("client", [call[0] for call in CALLS])

    def test_wrong_bearer_is_401_and_never_calls_ec2(self):
        response = self.module.handler(event("POST", "Bearer wrong"), None)
        self.assertEqual(response["statusCode"], 401)
        self.assertNotIn("ec2.start_instances", [call[0] for call in CALLS])

    def test_scheme_is_case_insensitive(self):
        response = self.module.handler(event("POST", "bearer " + TOKEN), None)
        self.assertEqual(response["statusCode"], 200)

    def test_unsupported_method_is_405_before_auth(self):
        response = self.module.handler(event("PUT"), None)
        self.assertEqual(response["statusCode"], 405)
        self.assertEqual(CALLS, [])

    def test_post_starts_the_instance(self):
        response = self.module.handler(event("POST", "Bearer " + TOKEN), None)
        self.assertEqual(response["statusCode"], 200)
        self.assertEqual(self.body(response)["state"], "running")
        self.assertIn(("ec2.start_instances", ("i-test",)), CALLS)

    def test_get_does_not_start(self):
        response = self.module.handler(event("GET", "Bearer " + TOKEN), None)
        self.assertEqual(response["statusCode"], 200)
        self.assertNotIn("ec2.start_instances", [call[0] for call in CALLS])
        self.assertIn("ec2.describe_instances", [call[0] for call in CALLS])

    def test_unusable_expected_token_fails_closed_without_ec2(self):
        values = ("REPLACE_ME", "", "   ", "s" * 31, " " * 10 + "s" * 31 + " " * 10)
        for value in values:
            for method in ("POST", "GET"):
                presented_set = {value.strip() or "x", "REPLACE_ME", value or "x"}
                for presented in presented_set:
                    with self.subTest(value=value, method=method, presented=presented):
                        self.module._clear_token_cache()
                        CALLS.clear()
                        SSM["value"] = value
                        response = self.call(method, "Bearer " + presented)
                        self.assertEqual(response["statusCode"], 401)
                        self.assertEqual(self.body(response), {"status": "unauthorized"})
                        self.assertNotIn("ec2.start_instances", self.names())
                        self.assertNotIn(("client", "ec2", "us-east-1"), CALLS)

    def test_unusable_token_logs_misconfigured_without_secrets(self):
        SSM["value"] = "REPLACE_ME"
        self.call("POST", "Bearer REPLACE_ME")
        lines = self.out.getvalue().splitlines()
        self.assertEqual(lines, ['{"event":"misconfigured"}'])
        for forbidden in ("REPLACE_ME", "Bearer", "authorization", TOKEN):
            self.assertNotIn(forbidden, self.out.getvalue())
        SSM["value"] = TOKEN
        self.module._clear_token_cache()
        self.out.truncate(0)
        self.out.seek(0)
        self.call("POST", "Bearer wrong")
        self.assertNotIn(TOKEN, self.out.getvalue())
        self.assertNotIn("wrong", self.out.getvalue())

    def test_unusable_token_is_not_cached(self):
        SSM["value"] = "REPLACE_ME"
        self.assertEqual(self.call("GET", "Bearer REPLACE_ME")["statusCode"], 401)
        SSM["value"] = TOKEN
        self.assertEqual(self.call("GET", "Bearer " + TOKEN)["statusCode"], 200)
        self.assertEqual(self.names().count("ssm.get_parameter"), 2)

    def test_ssm_error_is_not_cached(self):
        SSM["error"] = CLIENT_ERROR("boom")
        response = self.call("POST", "Bearer " + TOKEN)
        self.assertEqual(response["statusCode"], 401)
        self.assertNotIn("ec2.start_instances", self.names())
        SSM["error"] = None
        self.assertEqual(self.call("POST", "Bearer " + TOKEN)["statusCode"], 200)

    def test_valid_token_is_cached_within_ttl(self):
        self.assertEqual(self.call("GET", "Bearer " + TOKEN)["statusCode"], 200)
        self.now[0] += 299
        self.assertEqual(self.call("GET", "Bearer " + TOKEN)["statusCode"], 200)
        self.assertEqual(self.names().count("ssm.get_parameter"), 1)

    def test_cached_token_expires_after_ttl(self):
        self.assertEqual(self.call("GET", "Bearer " + TOKEN)["statusCode"], 200)
        new = "u" * 40
        SSM["value"] = new
        self.now[0] += 10
        self.assertEqual(self.call("GET", "Bearer " + TOKEN)["statusCode"], 200)
        self.now[0] += 290
        self.assertEqual(self.call("GET", "Bearer " + TOKEN)["statusCode"], 401)
        self.assertEqual(self.call("GET", "Bearer " + new)["statusCode"], 200)

    def test_non_ascii_bearer_is_401_not_an_error(self):
        response = self.call("POST", "Bearer tok\u00e9n")
        self.assertEqual(response["statusCode"], 401)
        self.assertNotIn("ec2.start_instances", self.names())

    def test_oversized_bearer_is_401_without_ssm(self):
        response = self.call("POST", "Bearer " + "a" * 257)
        self.assertEqual(response["statusCode"], 401)
        self.assertNotIn("ssm.get_parameter", self.names())

    def test_presented_token_is_not_trimmed(self):
        response = self.call("POST", "Bearer " + TOKEN + " ")
        self.assertEqual(response["statusCode"], 401)

    # --- volume parking (#61) -------------------------------------------------

    def parking(self):
        os.environ["PARKING_STATE_MACHINE_ARN"] = ARN

    def sfn_calls(self, name):
        return [call[1] for call in CALLS if call[0] == name]

    def test_parking_post_stopped_starts_one_restore(self):
        self.parking()
        EC2["state"] = "stopped"
        response = self.call("POST", "Bearer " + TOKEN)
        self.assertEqual(response["statusCode"], 202)
        self.assertEqual(
            self.body(response),
            {
                "status": "accepted",
                "instance_id": "i-test",
                "state": "stopped",
                "phase": "restore:requested",
                "restore": "started",
            },
        )
        self.assertEqual(
            self.sfn_calls("sfn.start_execution"),
            [
                {
                    "stateMachineArn": ARN,
                    "name": "restore-remote_start-19700101T000000Z-ab12",
                    "input": '{"action":"restore","requested_by":"remote_start"}',
                }
            ],
        )
        self.assertNotIn("ec2.start_instances", self.names())

    def test_parking_post_stopping_also_restores(self):
        self.parking()
        EC2["state"] = "stopping"
        response = self.call("POST", "Bearer " + TOKEN)
        self.assertEqual(response["statusCode"], 202)
        self.assertEqual(self.body(response)["state"], "stopping")
        self.assertEqual(len(self.sfn_calls("sfn.start_execution")), 1)

    def test_parking_post_running_or_pending_does_not_start(self):
        self.parking()
        for state in ("running", "pending"):
            with self.subTest(state=state):
                CALLS.clear()
                EC2["state"] = state
                response = self.call("POST", "Bearer " + TOKEN)
                self.assertEqual(response["statusCode"], 200)
                self.assertEqual(self.body(response)["state"], state)
                self.assertNotIn("sfn.start_execution", self.names())
                self.assertNotIn("sfn.list_executions", self.names())
                self.assertNotIn("ec2.start_instances", self.names())

    def test_parking_running_restore_is_not_duplicated(self):
        self.parking()
        EC2["state"] = "stopped"
        SFN["running"] = [{"name": "restore-cli-x"}]
        response = self.call("POST", "Bearer " + TOKEN)
        self.assertEqual(response["statusCode"], 202)
        self.assertEqual(self.body(response)["restore"], "in_progress")
        self.assertEqual(self.body(response)["phase"], "restore:requested")
        self.assertNotIn("sfn.start_execution", self.names())
        EC2["tags"] = [{"Key": "DataState", "Value": "v=1 phase=restore:creating progress=10 since=2026-12-26T10:00:00Z updated=2026-12-26T10:00:00Z cycle=r-1"}]
        response = self.call("POST", "Bearer " + TOKEN)
        self.assertEqual(self.body(response)["phase"], "restore:creating")

    def test_parking_other_running_executions_do_not_count(self):
        self.parking()
        EC2["state"] = "stopped"
        SFN["running"] = [{"name": "park-x"}]
        response = self.call("POST", "Bearer " + TOKEN)
        self.assertEqual(self.body(response)["restore"], "started")
        self.assertEqual(len(self.sfn_calls("sfn.start_execution")), 1)

    def test_parking_execution_already_exists_is_in_progress(self):
        self.parking()
        EC2["state"] = "stopped"
        SFN["start_error"] = CLIENT_ERROR("exists", {"Error": {"Code": "ExecutionAlreadyExists"}})
        response = self.call("POST", "Bearer " + TOKEN)
        self.assertEqual(response["statusCode"], 202)
        self.assertEqual(self.body(response)["restore"], "in_progress")

    def test_parking_sfn_errors_are_502_without_ec2_start(self):
        self.parking()
        EC2["state"] = "stopped"
        for key in ("start_error", "list_error"):
            with self.subTest(key=key):
                SFN.update(start_error=None, list_error=None)
                SFN[key] = CLIENT_ERROR("boom", {"Error": {"Code": "AccessDeniedException"}})
                CALLS.clear()
                response = self.call("POST", "Bearer " + TOKEN)
                self.assertEqual(response["statusCode"], 502)
                self.assertEqual(self.body(response), {"status": "aws_error"})
                self.assertNotIn("ec2.start_instances", self.names())

    def test_parking_unavailable_states_are_409(self):
        self.parking()
        for state in ("shutting-down", "terminated", "unknown"):
            with self.subTest(state=state):
                CALLS.clear()
                EC2["state"] = state
                response = self.call("POST", "Bearer " + TOKEN)
                self.assertEqual(response["statusCode"], 409)
                self.assertNotIn("sfn.start_execution", self.names())
                self.assertNotIn("ec2.start_instances", self.names())

    def test_parking_get_reports_phase(self):
        self.parking()
        EC2["state"] = "stopped"
        good = "v=1 phase=parked progress=100 since=2026-12-26T10:00:00Z updated=2026-12-26T10:00:00Z cycle=r-1"
        EC2["tags"] = [{"Key": "DataState", "Value": good}]
        response = self.call("GET", "Bearer " + TOKEN)
        self.assertEqual(response["statusCode"], 200)
        self.assertEqual(self.body(response)["phase"], "parked")
        self.assertNotIn("sfn.start_execution", self.names())
        for bad in ("v=2 phase=parked", "v=1 phase=$(touch x)", "v=1 phase=PARKED", "v=1 phase=" + "a" * 40, 5):
            with self.subTest(bad=bad):
                EC2["tags"] = [{"Key": "DataState", "Value": bad}]
                self.assertIsNone(self.body(self.call("GET", "Bearer " + TOKEN))["phase"])

    def test_parking_never_calls_start_instances(self):
        self.parking()
        for state in ("pending", "running", "shutting-down", "terminated", "stopping", "stopped", "unknown"):
            for method in ("GET", "POST"):
                with self.subTest(state=state, method=method):
                    CALLS.clear()
                    EC2["state"] = state
                    self.call(method, "Bearer " + TOKEN)
                    self.assertNotIn("ec2.start_instances", self.names())

    def test_parking_invalid_arn_is_500_before_auth(self):
        os.environ["PARKING_STATE_MACHINE_ARN"] = "arn:aws:states:us-east-1:123456789012:execution:agent-host-parking:x"
        response = self.call("POST", "Bearer " + TOKEN)
        self.assertEqual(response["statusCode"], 500)
        self.assertEqual(CALLS, [])

    def test_parking_unauthorized_creates_no_clients(self):
        self.parking()
        response = self.call("POST", "Bearer wrong")
        self.assertEqual(response["statusCode"], 401)
        self.assertNotIn(("client", "ec2", "us-east-1"), CALLS)
        self.assertNotIn(("client", "stepfunctions", "us-east-1"), CALLS)

    def test_token_usable_semantics(self):
        usable = self.module._token_usable
        self.assertIs(usable(None), False)
        self.assertIs(usable("x" * 20 + " " * 20), False)
        self.assertIs(usable("x" * 32), True)
        self.assertIs(usable("REPLACE_ME"), False)


if __name__ == "__main__":
    unittest.main(verbosity=2)
