"""Stop only the configured host when its composite heartbeat alarm fires."""

import os

import boto3


def handler(event, context):
    if (
        event.get("source") != "aws.cloudwatch"
        or event.get("alarmArn") != os.environ["ALARM_ARN"]
        or event.get("alarmData", {}).get("state", {}).get("value") != "ALARM"
    ):
        return {"stopped": False}
    instance_id = os.environ["INSTANCE_ID"]
    boto3.client("ec2").stop_instances(InstanceIds=[instance_id])
    return {"stopped": True}
