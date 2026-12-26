region                     = "us-east-1"
name                       = "agent-host"
arch                       = "arm64"
instance_type              = "m7g.large"
agent_host_runtime         = "paseo"
agent_host_runtime_version = null
enable_remote_start        = true
enable_control_app         = true
enable_tailscale           = false
enable_cloudwatch_logs     = false
enable_volume_parking      = true
data_volume_gb             = 100
max_uptime_hours           = 12
monthly_budget_usd         = 20
# EBS Provisioned Rate for Volume Initialization in us-east-1, USD per GiB of
# full snapshot size, 201-300 MiB/s tier (the fast start uses 300 MiB/s; the
# 100-200 MiB/s tier is 0.0024). Source: https://aws.amazon.com/ebs/pricing/
# (checked 2026-12-26).
volume_init_usd_per_gib = 0.0036
