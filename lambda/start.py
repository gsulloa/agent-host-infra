"""Start or inspect the agent host behind a Lambda Function URL.

Contract:
  POST /  start the instance (idempotent), then return its state
  GET  /  return the current state
  other   405
  missing/invalid bearer   401 before any EC2 call

The token is read from SSM and compared in constant time. Nothing from the
request (headers included) is logged.
"""

import hmac
import json
import os

import boto3
from botocore.exceptions import BotoCoreError, ClientError

INSTANCE_ID = os.environ.get("INSTANCE_ID", "")
TOKEN_PARAM_NAME = os.environ.get("TOKEN_PARAM_NAME", "")
REGION = os.environ.get("AWS_REGION") or os.environ.get("AWS_DEFAULT_REGION")

_token_cache = None


def _response(status_code, body):
    return {
        "statusCode": status_code,
        "headers": {"content-type": "application/json"},
        "body": json.dumps(body),
    }


def _token():
    global _token_cache
    if _token_cache is None:
        client = boto3.client("ssm", region_name=REGION)
        response = client.get_parameter(Name=TOKEN_PARAM_NAME, WithDecryption=True)
        _token_cache = response["Parameter"]["Value"]
    return _token_cache


def _header(headers, name):
    wanted = name.lower()
    for key, value in (headers or {}).items():
        if key.lower() == wanted:
            return value or ""
    return ""


def _method(event):
    return (
        event.get("requestContext", {}).get("http", {}).get("method")
        or event.get("httpMethod")
        or ""
    ).upper()


def _authorized(event):
    header = _header(event.get("headers"), "authorization")
    scheme, _, presented = header.partition(" ")
    if scheme.lower() != "bearer" or not presented:
        return False
    try:
        expected = _token()
    except (BotoCoreError, ClientError, KeyError):
        return False
    if not expected:
        return False
    return hmac.compare_digest(presented, expected)


def _instance_state(ec2):
    response = ec2.describe_instances(InstanceIds=[INSTANCE_ID])
    reservations = response.get("Reservations") or []
    if not reservations or not reservations[0].get("Instances"):
        return "unknown"
    return reservations[0]["Instances"][0]["State"]["Name"]


def handler(event, context):
    del context  # unused
    method = _method(event)

    if method not in ("GET", "POST"):
        return _response(405, {"status": "method_not_allowed"})

    if not INSTANCE_ID or not TOKEN_PARAM_NAME:
        return _response(500, {"status": "misconfigured"})

    if not _authorized(event):
        return _response(401, {"status": "unauthorized"})

    ec2 = boto3.client("ec2", region_name=REGION)
    try:
        if method == "POST":
            ec2.start_instances(InstanceIds=[INSTANCE_ID])
        state = _instance_state(ec2)
    except (BotoCoreError, ClientError):
        return _response(502, {"status": "aws_error"})

    return _response(
        200,
        {"status": "ok", "instance_id": INSTANCE_ID, "state": state},
    )
