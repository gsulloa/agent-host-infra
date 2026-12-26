"""AWS plumbing shared by the parking handlers: lazy clients, error mapping.

Clients are created on first use so importing the modules (tests, cold start)
never touches the network or the environment.
"""
import os
from datetime import datetime, timezone
from decimal import Decimal

import boto3
from botocore.exceptions import ClientError

import parking_core as core

_CLIENTS = {}
LOCK_KEY = {"pk": "lock", "sk": "lock"}


class AwsCodeError(Exception):
    """A non-transient AWS error; handlers turn it into ParkingError aws_error."""

    def __init__(self, aws_code):
        self.aws_code = aws_code
        super().__init__(aws_code)


class ConditionFailed(AwsCodeError):
    """DynamoDB ConditionalCheckFailedException."""

    def __init__(self):
        super().__init__("ConditionalCheckFailedException")


def now():
    return datetime.now(timezone.utc)


def env(name):
    value = os.environ.get(name)
    if value is None:
        raise core.ParkingError("internal", f"missing environment variable {name}")
    return value


def _client(name):
    if name not in _CLIENTS:
        _CLIENTS[name] = boto3.client(name)
    return _CLIENTS[name]


def ec2():
    return _client("ec2")


def ssm():
    return _client("ssm")


def sfn():
    return _client("stepfunctions")


def table():
    if "table" not in _CLIENTS:
        _CLIENTS["table"] = boto3.resource("dynamodb").Table(env("TABLE_NAME"))
    return _CLIENTS["table"]


def config():
    return {
        "instance_id": env("INSTANCE_ID"), "project": env("PROJECT"), "kms_key_arn": env("KMS_KEY_ARN"),
        "availability_zone": os.environ.get("AVAILABILITY_ZONE", ""),
        "root_device": os.environ.get("ROOT_DEVICE_NAME", "/dev/sda1"),
        "data_device": os.environ.get("DATA_DEVICE_NAME", "/dev/sdg"),
        "root_volume_name": os.environ.get("ROOT_VOLUME_NAME", ""),
        "data_volume_name": os.environ.get("DATA_VOLUME_NAME", ""),
    }


def call(fn, **kwargs):
    """Runs an SDK call mapping ClientError to the repo's exceptions."""
    try:
        return fn(**kwargs)
    except ClientError as exc:
        code = exc.response.get("Error", {}).get("Code", "Unknown")
        if code in core.TRANSIENT_CODES:
            raise core.TransientAwsError(code) from exc
        if code == "ConditionalCheckFailedException":
            raise ConditionFailed() from exc
        raise AwsCodeError(code) from exc


def plain(value):
    """DynamoDB numbers come back as Decimal; normalize to int/float."""
    if isinstance(value, Decimal):
        return int(value) if value == value.to_integral_value() else float(value)
    if isinstance(value, dict):
        return {k: plain(v) for k, v in value.items()}
    if isinstance(value, list):
        return [plain(v) for v in value]
    return value


def get_item(key):
    item = call(table().get_item, Key=key, ConsistentRead=True).get("Item")
    return plain(item) if item else None


def describe_all(fn, field, **kwargs):
    """Follows NextToken for the Describe* calls."""
    items, token = [], None
    while True:
        extra = {"NextToken": token} if token else {}
        page = call(fn, **kwargs, **extra)
        items.extend(page.get(field, []))
        token = page.get("NextToken")
        if not token:
            return items
