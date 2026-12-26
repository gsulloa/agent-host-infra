# Lock, state and duration history of the parking Step Function (#60).
# pk/sk layout: lock, state, cycle#<id>, history#<action>.
resource "aws_dynamodb_table" "parking" {
  name                        = local.table_name
  billing_mode                = "PAY_PER_REQUEST"
  hash_key                    = "pk"
  range_key                   = "sk"
  deletion_protection_enabled = true
  tags                        = var.tags

  attribute {
    name = "pk"
    type = "S"
  }

  attribute {
    name = "sk"
    type = "S"
  }

  ttl {
    attribute_name = "expires_at"
    enabled        = true
  }

  server_side_encryption {
    enabled     = true
    kms_key_arn = local.vp.kms_key_arn
  }

  point_in_time_recovery {
    enabled = true
  }

  lifecycle {
    prevent_destroy = true
  }
}

# Keeps a deleted cycle snapshot recoverable. Recycle Bin cannot lock tag-level
# retention rules (only Region-level ones), and a Region-level rule would retain
# every snapshot of the account, so this rule is intentionally unlocked.
resource "aws_rbin_rule" "cycle_snapshots" {
  description   = "Keep deleted volume parking snapshots for ${var.snapshot_recycle_bin_days} days"
  resource_type = "EBS_SNAPSHOT"
  tags          = var.tags

  resource_tags {
    resource_tag_key   = "AgentHostParking"
    resource_tag_value = "cycle"
  }

  retention_period {
    retention_period_value = var.snapshot_recycle_bin_days
    retention_period_unit  = "DAYS"
  }

  lifecycle {
    prevent_destroy = true
  }
}
