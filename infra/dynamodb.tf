###############################################################################
# Single table, one partition per device:
#   PK device_id | SK "STATE"            -> current state (1 item per device)
#   PK device_id | SK "H#<epoch_ms:013>" -> one item per reading, expires via TTL
#
# "Current state + recent history of ONE device" is a single-partition access
# pattern: one GetItem + one Query, no scans, no GSIs.
###############################################################################

resource "aws_dynamodb_table" "telemetry" {
  name         = "${local.name}-telemetry"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "device_id"
  range_key    = "sk"

  attribute {
    name = "device_id"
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

  # Continuous backups: restore to any second of the last 35 days.
  point_in_time_recovery {
    enabled = true
  }

  deletion_protection_enabled = var.table_deletion_protection
}
