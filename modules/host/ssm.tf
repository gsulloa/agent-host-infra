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

  common_secrets  = toset(["gh_token", "claude_code_oauth_token", "anthropic_api_key", "openai_api_key"])
  runtime_secrets = toset(local.runtime_required_secrets)
}

check "runtime_manifest_matches_variable" {
  assert {
    condition     = local.runtime_manifest_name == var.runtime
    error_message = "RUNTIME_NAME in manifest.env does not match the selected runtime."
  }
}

resource "aws_ssm_parameter" "config" {
  for_each = merge(local.config_parameters, local.optional_config_parameters)

  name  = "/agent-host/config/${each.key}"
  type  = "String"
  value = each.value
  tags  = var.tags
}

# Secret values are set out of band with `put-parameter --overwrite --key-id
# alias/agent-host`. SSM then reports the alias as KeyId while the config uses
# the CMK ARN; any update would make the provider re-put the value read during
# refresh. Ignore both so Terraform never rewrites a secret after creation.
resource "aws_ssm_parameter" "common_secret" {
  for_each = local.common_secrets

  name   = "/agent-host/common/${each.key}"
  type   = "SecureString"
  value  = "REPLACE_ME"
  key_id = var.kms_key_arn
  tags   = var.tags

  lifecycle {
    ignore_changes  = [value, key_id]
    prevent_destroy = true
  }
}

resource "aws_ssm_parameter" "runtime_secret" {
  for_each = local.runtime_secrets

  name   = "/agent-host/runtime/${var.runtime}/${each.key}"
  type   = "SecureString"
  value  = "REPLACE_ME"
  key_id = var.kms_key_arn
  tags   = var.tags

  lifecycle {
    ignore_changes  = [value, key_id]
    prevent_destroy = true
  }
}

resource "aws_ssm_parameter" "remote_start_token" {
  count = var.enable_remote_start ? 1 : 0

  name   = "/agent-host/remote-start/token"
  type   = "SecureString"
  value  = "REPLACE_ME"
  key_id = var.kms_key_arn
  tags   = var.tags

  lifecycle {
    ignore_changes  = [value, key_id]
    prevent_destroy = true
  }
}
