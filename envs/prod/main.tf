provider "aws" {
  region = var.region

  default_tags {
    tags = local.common_tags
  }
}

data "aws_caller_identity" "current" {}

data "aws_kms_alias" "agent_host" {
  name = "alias/${var.name}"
}

data "aws_s3_bucket" "artifacts" {
  bucket = "${data.aws_caller_identity.current.account_id}-${var.name}-artifacts"
}

locals {
  common_tags = merge(
    {
      Project   = var.name
      ManagedBy = "terraform"
    },
    var.tags,
  )

  # Parse host/runtimes/<runtime>/manifest.env (KEY=value lines, optional
  # quotes). The runtime name never appears in modules/ or the host core.
  runtime_manifest_path = "${path.root}/../../host/runtimes/${var.agent_host_runtime}/manifest.env"
  runtime_manifest_raw  = try(file(local.runtime_manifest_path), "")

  runtime_manifest_lines = [
    for line in split("\n", local.runtime_manifest_raw) :
    trimspace(line)
    if trimspace(line) != "" && !startswith(trimspace(line), "#")
  ]

  runtime_manifest = {
    for line in local.runtime_manifest_lines :
    regex("^([A-Za-z0-9_]+)=(.*)$", line)[0] => trim(regex("^([A-Za-z0-9_]+)=(.*)$", line)[1], "\"")
    if can(regex("^([A-Za-z0-9_]+)=(.*)$", line))
  }

  runtime_name = lookup(local.runtime_manifest, "RUNTIME_NAME", var.agent_host_runtime)

  runtime_version = coalesce(
    var.agent_host_runtime_version,
    lookup(local.runtime_manifest, "RUNTIME_DEFAULT_VERSION", "0.0.0"),
  )

  runtime_archs = compact(split(" ", replace(lookup(local.runtime_manifest, "RUNTIME_ARCHS", ""), ",", " ")))

  runtime_local_ports = compact(split(",", replace(lookup(local.runtime_manifest, "RUNTIME_LOCAL_PORTS", ""), " ", ",")))

  runtime_extra_egress = compact(split(",", replace(lookup(local.runtime_manifest, "RUNTIME_EXTRA_EGRESS", ""), " ", ",")))
}

check "runtime_arch_supported" {
  assert {
    condition     = length(local.runtime_archs) == 0 || contains(local.runtime_archs, var.arch)
    error_message = "The selected runtime does not list this arch in RUNTIME_ARCHS."
  }
}

check "runtime_local_ports_valid" {
  assert {
    condition = alltrue([
      for port in local.runtime_local_ports :
      can(regex("^[0-9]{1,5}$", port)) &&
      try(tonumber(port), 0) > 0 &&
      try(tonumber(port), 0) < 65536
    ])
    error_message = "RUNTIME_LOCAL_PORTS must contain TCP ports between 1 and 65535."
  }
}

check "runtime_extra_egress_valid" {
  assert {
    condition = alltrue([
      for rule in local.runtime_extra_egress :
      can(regex("^(tcp|udp):[0-9]{1,5}$", rule))
    ])
    error_message = "RUNTIME_EXTRA_EGRESS must contain values like tcp:11434 or udp:41641."
  }
}

check "tailscale_not_implemented" {
  assert {
    condition     = !var.enable_tailscale
    error_message = "Tailscale is documented but not implemented in this issue; leave enable_tailscale = false."
  }
}

check "alert_email_configured" {
  assert {
    condition     = var.alert_email != null
    error_message = "alert_email is not set: this plan removes the SNS email subscription and the budget notifications. Export TF_VAR_alert_email or set it in the gitignored envs/prod/local.auto.tfvars."
  }
}

module "network" {
  source = "../../modules/network"

  name                 = var.name
  vpc_cidr             = var.vpc_cidr
  subnet_cidr          = var.subnet_cidr
  runtime_extra_egress = local.runtime_extra_egress
  tags                 = local.common_tags
}

module "host" {
  source = "../../modules/host"

  region                 = var.region
  name                   = var.name
  arch                   = var.arch
  instance_type          = var.instance_type
  root_volume_gb         = var.root_volume_gb
  data_volume_gb         = var.data_volume_gb
  enable_volume_parking  = var.enable_volume_parking
  idle_minutes           = var.idle_minutes
  boot_grace_minutes     = var.boot_grace_minutes
  warn_minutes           = var.warn_minutes
  max_uptime_hours       = var.max_uptime_hours
  node_version           = var.node_version
  agent_clis             = var.agent_clis
  agents_pipeline_repo   = var.agents_pipeline_repo
  ssh_public_key         = var.ssh_public_key
  enable_remote_start    = var.enable_remote_start
  enable_cloudwatch_logs = var.enable_cloudwatch_logs
  enable_cpu_idle_safety = var.enable_cpu_idle_safety
  alert_email            = var.alert_email
  monthly_budget_usd     = var.monthly_budget_usd
  instance_hourly_usd    = var.instance_hourly_usd
  tags                   = local.common_tags
  runtime                = local.runtime_name
  runtime_version        = local.runtime_version
  runtime_manifest       = local.runtime_manifest
  kms_key_arn            = data.aws_kms_alias.agent_host.target_key_arn
  artifacts_bucket       = data.aws_s3_bucket.artifacts.bucket
  subnet_id              = module.network.subnet_id
  availability_zone      = module.network.availability_zone
  security_group_id      = module.network.security_group_id
}

module "remote_start" {
  source = "../../modules/remote_start"
  count  = var.enable_remote_start ? 1 : 0

  name             = var.name
  region           = var.region
  instance_id      = module.host.instance_id
  instance_arn     = module.host.instance_arn
  token_param_name = module.host.remote_start_token_param
  kms_key_arn      = data.aws_kms_alias.agent_host.target_key_arn
  tags             = local.common_tags

  volume_parking_enabled    = var.enable_volume_parking
  parking_state_machine_arn = one(module.parking[*].state_machine_arn)
}

module "control_app" {
  source = "../../modules/control_app"
  count  = var.enable_control_app ? 1 : 0

  name                = var.name
  region              = var.region
  instance_id         = module.host.instance_id
  instance_arn        = module.host.instance_arn
  kms_key_arn         = data.aws_kms_alias.agent_host.target_key_arn
  alerts_topic_arn    = module.host.alerts_topic_arn
  instance_hourly_usd = var.instance_hourly_usd
  ebs_gb              = var.root_volume_gb + var.data_volume_gb
  max_uptime_hours    = var.max_uptime_hours
  max_hold_hours      = var.control_app_max_hold_hours
  session_days        = var.control_app_session_days
  paused              = var.control_app_paused
  runtime_local_ports = module.host.runtime_local_ports
  tags                = local.common_tags

  volume_parking_enabled    = var.enable_volume_parking
  parking_state_machine_arn = one(module.parking[*].state_machine_arn)
  parking_table_name        = one(module.parking[*].table_name)
  parking_table_arn         = one(module.parking[*].table_arn)
  schedule_max_days         = var.control_app_schedule_max_days
  volume_init_usd_per_gib   = var.volume_init_usd_per_gib
  ready_email_enabled       = var.alert_email != null
}

module "parking" {
  source = "../../modules/parking"
  count  = var.enable_volume_parking ? 1 : 0

  name             = var.name
  region           = var.region
  volume_parking   = module.host.volume_parking
  alerts_topic_arn = module.host.alerts_topic_arn
  tags             = local.common_tags

  # Kill switch and snapshot retention (#63).
  triggers_enabled           = var.volume_parking_triggers_enabled
  snapshot_keep_last         = var.volume_parking_keep_last
  snapshot_keep_daily_days   = var.volume_parking_keep_daily_days
  snapshot_retention_dry_run = var.volume_parking_retention_dry_run
}

# make up discovers the restore state machine here (#61); only with the flag.
resource "aws_ssm_parameter" "parking_state_machine_arn" {
  #checkov:skip=CKV2_AWS_34:Non-secret state machine ARN stored as String for make up discovery
  count = var.enable_volume_parking ? 1 : 0

  name  = "/agent-host/config/parking_state_machine_arn"
  type  = "String"
  value = module.parking[0].state_machine_arn
  tags  = local.common_tags
}
