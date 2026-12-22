"""Start or inspect the agent host behind a Lambda Function URL.

Contract:
  POST /  start the instance (idempotent), then return its state
  GET  /  return the current state
  other   405
  missing/invalid bearer   401 before any EC2 call

The token is read from SSM and compared in constant time. Nothing from the
request (headers included) is logged.

The expected token must be usable: not empty, not REPLACE_ME and at least 32
characters after strip(). Otherwise every request gets 401 and the function
logs {"event":"misconfigured"}. A usable token is cached for at most 300 s;
unusable values and SSM errors are never cached.
"""

import hashlib
import hmac
import json
import os
import sys
import time

import boto3
from botocore.exceptions import BotoCoreError, ClientError

INSTANCE_ID = os.environ.get("INSTANCE_ID", "")
TOKEN_PARAM_NAME = os.environ.get("TOKEN_PARAM_NAME", "")
REGION = os.environ.get("AWS_REGION") or os.environ.get("AWS_DEFAULT_REGION")

# Mirrors lambda/control/auth.py; duplicated because the deployment zip only
# contains this file.
PLACEHOLDER = "REPLACE_ME"
MIN_TOKEN_LENGTH = 32
MAX_PRESENTED_LENGTH = 256
TOKEN_TTL_SECONDS = 300

# Replaceable in tests.
monotonic = time.monotonic

_token_cache = {"value": None, "at": None}


def _response(status_code, body):
    return {
        "statusCode": status_code,
        "headers": {"content-type": "application/json"},
        "body": json.dumps(body),
    }


def _clear_token_cache():
    _token_cache["value"] = None
    _token_cache["at"] = None


def _token_usable(value):
    if not isinstance(value, str):
        return False
    stripped = value.strip()
    return bool(stripped) and stripped != PLACEHOLDER and len(stripped) >= MIN_TOKEN_LENGTH


def _token():
    """Return the expected token, or None when it is not usable.

    Only usable values are cached, for at most TOKEN_TTL_SECONDS. SSM errors
    propagate and are never cached.
    """
    now = monotonic()
    cached_at = _token_cache["at"]
    if cached_at is not None and now - cached_at < TOKEN_TTL_SECONDS:
        return _token_cache["value"]
    _clear_token_cache()
    client = boto3.client("ssm", region_name=REGION)
    response = client.get_parameter(Name=TOKEN_PARAM_NAME, WithDecryption=True)
    value = response["Parameter"]["Value"]
    if not _token_usable(value):
        return None
    _token_cache["value"] = value
    _token_cache["at"] = now
    return value


def _log(event_name):
    # Only fixed event names; never tokens, headers or request data.
    sys.stdout.write(json.dumps({"event": event_name}, separators=(",", ":")) + "\n")


def _matches(presented, expected):
    # Digests keep the comparison constant-time and avoid the TypeError that
    # hmac.compare_digest raises on non-ASCII str.
    try:
        return hmac.compare_digest(
            hashlib.sha256(presented.encode("utf-8")).digest(),
            hashlib.sha256(expected.encode("utf-8")).digest(),
        )
    except UnicodeError:
        return False


def _header(headers, name):
    wanted = name.lower()
    for key, value in (headers or {}).items():
        if key.lower() == wanted:
            return value if isinstance(value, str) else ""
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
    if len(presented) > MAX_PRESENTED_LENGTH:
        return False
    try:
        expected = _token()
    except (BotoCoreError, ClientError, KeyError, TypeError):
        return False
    if expected is None:
        _log("misconfigured")
        return False
    return _matches(presented, expected)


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
