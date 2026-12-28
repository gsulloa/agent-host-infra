locals {
  runtime_manifest_name    = lookup(var.runtime_manifest, "RUNTIME_NAME", var.runtime)
  runtime_local_ports      = compact(split(",", replace(lookup(var.runtime_manifest, "RUNTIME_LOCAL_PORTS", ""), " ", ",")))
  runtime_required_secrets = compact(split(",", replace(lookup(var.runtime_manifest, "RUNTIME_REQUIRED_SECRETS", ""), " ", ",")))

  config_parameters = {
    runtime             = var.runtime
    runtime_version     = var.runtime_version
    idle_minutes        = tostring(var.idle_minutes)
    boot_grace_minutes  = tostring(var.boot_grace_minutes)
    warn_minutes        = tostring(var.warn_minutes)
    max_uptime_hours    = tostring(var.max_uptime_hours)
    data_volume_gb      = tostring(var.data_volume_gb)
    node_version        = var.node_version
    agent_clis          = join(",", var.agent_clis)
    runtime_local_ports = join(",", local.runtime_local_ports)
    alerts_topic_arn    = aws_sns_topic.alerts.arn
    artifact_bucket     = var.artifacts_bucket
    artifact_region     = var.region
  }

  # Optional and kept out of the repo. SSM rejects empty values, so the
  # parameter only exists when the variable is set; provision treats a missing
  # one as "not configured".
  optional_config_parameters = {
    for key, value in { agents_pipeline_repo = var.agents_pipeline_repo } : key => value if value != ""
  }

  # Cycle parameters read by the volume parking Step Function (#60). Only
  # published with the flag on so the flag-off plan has no changes.
  volume_parking_parameters = var.enable_volume_parking ? {
    root_volume_gb = tostring(var.root_volume_gb)
    volume_parking = "enabled"
  } : {}

  common_secrets  = toset(["gh_token", "claude_code_oauth_token", "anthropic_api_key", "openai_api_key"])
  runtime_secrets = toset(local.runtime_required_secrets)

  remote_start_token_param_name = "/agent-host/remote-start/token"

  # Secret SecureStrings live outside Terraform (see removed blocks below).
  # Names only: a human creates them with the documented helpers.
  secret_parameter_names = concat(
    [for s in sort(local.common_secrets) : "/agent-host/common/${s}"],
    [for s in sort(local.runtime_secrets) : "/agent-host/runtime/${var.runtime}/${s}"],
    var.enable_remote_start ? [local.remote_start_token_param_name] : [],
  )
}

check "runtime_manifest_matches_variable" {
  assert {
    condition     = local.runtime_manifest_name == var.runtime
    error_message = "RUNTIME_NAME in manifest.env does not match the selected runtime."
  }
}

resource "aws_ssm_parameter" "config" {
  #checkov:skip=CKV2_AWS_34:Non-secret host configuration stored as String; secrets are SecureString parameters managed out of band
  for_each = merge(local.config_parameters, local.optional_config_parameters, local.volume_parking_parameters)

  name  = "/agent-host/config/${each.key}"
  type  = "String"
  value = each.value
  tags  = var.tags
}

# Secret SecureStrings are created and rotated out of band with the
# put_agent_secret helper (docs/operations.md#secrets). Terraform must not
# manage them: every refresh would store the decrypted value in the state,
# even with ignore_changes. These blocks forget the former resources in
# existing states without deleting the parameters or touching their values.
removed {
  from = aws_ssm_parameter.common_secret

  lifecycle {
    destroy = false
  }
}

removed {
  from = aws_ssm_parameter.runtime_secret

  lifecycle {
    destroy = false
  }
}

removed {
  from = aws_ssm_parameter.remote_start_token

  lifecycle {
    destroy = false
  }
}
