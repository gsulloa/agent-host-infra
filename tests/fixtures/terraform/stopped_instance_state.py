#!/usr/bin/env python3
"""Synthetic Terraform state of the stopped host instance (#59).

Usage: stopped_instance_state.py SCENARIO > terraform.tfstate
Scenarios: stale empty resized otherkey datadev datastate ebsoptfalse. Fake ids only.
"""
import copy
import json
import sys

scenario = sys.argv[1]
KMS = "arn:aws:kms:us-east-1:123456789012:key/11111111-2222-3333-4444-555555555555"
root = {"delete_on_termination": True, "device_name": "/dev/sda1", "encrypted": True,
        "iops": 3000, "kms_key_id": KMS, "tags": {}, "tags_all": {}, "throughput": 125,
        "volume_id": "vol-0aaaaaaaaaaaaaaa1", "volume_size": 30, "volume_type": "gp3"}
attrs = {
  "id": "i-0123456789abcdef0", "arn": "arn:aws:ec2:us-east-1:123456789012:instance/i-0123456789abcdef0",
  "ami": "ami-0123456789abcdef0", "instance_type": "m7g.large",
  "subnet_id": "subnet-0123456789abcdef0", "vpc_security_group_ids": ["sg-0123456789abcdef0"],
  "security_groups": [], "iam_instance_profile": "agent-host-host",
  "associate_public_ip_address": False, "ebs_optimized": True,
  "instance_initiated_shutdown_behavior": "stop", "disable_api_termination": True,
  "disable_api_stop": False, "user_data": "0f5f4f8f0a6a8d1f2b0d7e0b7f1a1a1a1a1a1a1a",
  "user_data_base64": None, "user_data_replace_on_change": False,
  "metadata_options": [{"http_endpoint": "enabled", "http_protocol_ipv6": "disabled", "http_put_response_hop_limit": 1,
                        "http_tokens": "required", "instance_metadata_tags": "enabled"}],
  "root_block_device": [root], "ebs_block_device": [], "ephemeral_block_device": [],
  "tags": {"Name": "agent-host-host", "IdleShutdown": "enabled"},
  "tags_all": {"Name": "agent-host-host", "IdleShutdown": "enabled"},
  "instance_state": "stopped", "get_password_data": False, "source_dest_check": True,
  "hibernation": False, "monitoring": False, "tenancy": "default", "force_destroy": False,
  "region": "us-east-1", "availability_zone": "us-east-1a", "key_name": "",
  "private_ip": "10.42.1.10", "public_ip": "", "public_dns": "", "placement_partition_number": 0,
  "cpu_options": [], "credit_specification": [], "enclave_options": [{"enabled": False}],
  "maintenance_options": [{"auto_recovery": "default"}], "capacity_reservation_specification": [],
  "private_dns_name_options": [], "network_interface": [], "primary_network_interface": [],
  "launch_template": [], "ipv6_addresses": [], "ipv6_address_count": 0,
  "secondary_private_ips": [], "secondary_network_interface": [], "volume_tags": None,
  "timeouts": None,
}
if scenario == "stale":      # what the provider leaves after refresh with no volumes (readBlockDevices)
    pass
elif scenario == "empty":    # worst case: state rebuilt (import) while parked
    attrs["root_block_device"] = []
elif scenario == "resized":  # root restored from snapshot bigger than config, new volume id
    r = copy.deepcopy(root); r["volume_size"] = 40; r["volume_id"] = "vol-0bbbbbbbbbbbbbbb2"; attrs["root_block_device"] = [r]
elif scenario == "otherkey": # root reported with another CMK (never expected; shows ForceNew)
    r = copy.deepcopy(root); r["kms_key_id"] = KMS.replace("5555", "6666"); attrs["root_block_device"] = [r]
elif scenario == "datadev":  # data volume attached by the Step Function on /dev/sdg
    attrs["ebs_block_device"] = [{"delete_on_termination": False, "device_name": "/dev/sdg", "encrypted": True,
        "iops": 3000, "kms_key_id": KMS, "snapshot_id": "snap-0ccccccccccccccc3", "tags": {}, "tags_all": {},
        "throughput": 125, "volume_id": "vol-0ddddddddddddddd4", "volume_size": 100, "volume_type": "gp3"}]
elif scenario == "datastate":  # the volume parking Step Function tags the instance (#60)
    state_tag = ("v=1 phase=parked progress=100 since=2026-12-26T10:00:00Z "
                 "updated=2026-12-26T10:30:00Z cycle=p-20261226T100000Z-1a2b3c")
    attrs["tags"] = {**attrs["tags"], "DataState": state_tag}
    attrs["tags_all"] = {**attrs["tags_all"], "DataState": state_tag}
elif scenario == "ebsoptfalse":
    attrs["ebs_optimized"] = False
else:
    sys.exit("unknown scenario")
state = {"version": 4, "serial": 1, "lineage": "spike59-" + scenario,
  "outputs": {}, "resources": [{"mode": "managed", "type": "aws_instance", "name": "host",
  "provider": "provider[\"registry.terraform.io/hashicorp/aws\"]",
  "instances": [{"schema_version": 2, "attributes": attrs, "sensitive_attributes": [], "private": None}]}],
  "check_results": None}
json.dump(state, sys.stdout, indent=1)
