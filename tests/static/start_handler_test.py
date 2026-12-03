"""Static/behavioral test for lambda/start.py with a stubbed AWS SDK.

Run directly with python3 or through tests/static/remote-start.bats.
No network, no credentials, no real Lambda.
"""

import importlib.util
import json
import os
import sys
import types
import unittest
from pathlib import Path

TOKEN = "test-token"
CALLS = []


class FakeSSM:
    def get_parameter(self, Name, WithDecryption):  # noqa: N803 - boto3 shape
        CALLS.append(("ssm.get_parameter", Name, WithDecryption))
        return {"Parameter": {"Value": TOKEN}}


class FakeEC2:
    def start_instances(self, InstanceIds):  # noqa: N803 - boto3 shape
        CALLS.append(("ec2.start_instances", tuple(InstanceIds)))

    def describe_instances(self, InstanceIds):  # noqa: N803 - boto3 shape
        CALLS.append(("ec2.describe_instances", tuple(InstanceIds)))
        return {
            "Reservations": [
                {"Instances": [{"State": {"Name": "running"}}]},
            ]
        }


def fake_client(name, region_name=None):
    CALLS.append(("client", name, region_name))
    return FakeSSM() if name == "ssm" else FakeEC2()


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
        pass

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


if __name__ == "__main__":
    unittest.main(verbosity=2)
