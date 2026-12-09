###############################################################################
# Device identity: one IoT Thing + one X.509 certificate per thermostat.
#
# The private key never leaves the operator's machine: scripts/create-device-csr.sh
# generates key + CSR locally, Terraform sends only the CSR and AWS IoT signs it.
# Result: no private key in the repo, in Terraform state, or in AWS.
###############################################################################

data "aws_iot_endpoint" "ats" {
  endpoint_type = "iot:Data-ATS"
}

resource "aws_iot_thing" "device" {
  for_each = toset(var.device_ids)

  name = each.value
  attributes = {
    model = "thermostat-v1"
  }
}

resource "aws_iot_certificate" "device" {
  for_each = toset(var.device_ids)

  csr    = file("${path.module}/../certs/${each.value}/device.csr")
  active = true
}

resource "aws_iot_thing_principal_attachment" "device" {
  for_each = toset(var.device_ids)

  thing     = aws_iot_thing.device[each.value].name
  principal = aws_iot_certificate.device[each.value].arn
}

# One policy for the whole fleet, scoped per device with policy variables:
#  - a certificate can only connect with clientId == the Thing it is attached to;
#  - it can only publish to its own topic, so device_id derived from the topic
#    in the IoT rule cannot be spoofed by another device;
#  - no subscribe/receive: devices are telemetry-only in this design.
resource "aws_iot_policy" "device" {
  name = "${local.name}-device"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "iot:Connect"
        Resource = "arn:${local.partition}:iot:${local.region}:${local.account_id}:client/$${iot:Connection.Thing.ThingName}"
        Condition = {
          Bool = { "iot:Connection.Thing.IsAttached" = "true" }
        }
      },
      {
        Effect   = "Allow"
        Action   = "iot:Publish"
        Resource = "arn:${local.partition}:iot:${local.region}:${local.account_id}:topic/${var.telemetry_topic_prefix}/$${iot:Connection.Thing.ThingName}"
      }
    ]
  })
}

resource "aws_iot_policy_attachment" "device" {
  for_each = toset(var.device_ids)

  policy = aws_iot_policy.device.name
  target = aws_iot_certificate.device[each.value].arn
}

###############################################################################
# Routing: one rule fans out every message to
#   1. Lambda (processing -> DynamoDB)
#   2. Firehose (raw archive -> S3), independent of Lambda health
# Rule action failures go to the DLQ.
###############################################################################

resource "aws_iot_topic_rule" "telemetry" {
  name        = local.rule_name
  description = "Route thermostat telemetry to processing and raw archive"
  enabled     = true
  sql_version = "2016-03-23"

  # device_id comes from the topic (enforced by the IoT policy), not the payload.
  sql = "SELECT *, topic(2) AS device_id, timestamp() AS received_at FROM '${var.telemetry_topic_prefix}/+'"

  lambda {
    function_arn = aws_lambda_function.ingest.arn
  }

  firehose {
    delivery_stream_name = aws_kinesis_firehose_delivery_stream.raw.name
    role_arn             = aws_iam_role.iot_rule.arn
    separator            = "\n"
  }

  error_action {
    sqs {
      queue_url  = aws_sqs_queue.dlq.url
      role_arn   = aws_iam_role.iot_rule.arn
      use_base64 = false
    }
  }

  depends_on = [aws_iam_role_policy.iot_rule]
}

data "aws_iam_policy_document" "iot_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["iot.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "iot_rule" {
  name                 = "${local.name}-iot-rule"
  assume_role_policy   = data.aws_iam_policy_document.iot_assume.json
  permissions_boundary = local.workload_boundary_arn
}

data "aws_iam_policy_document" "iot_rule" {
  statement {
    sid       = "ArchiveRaw"
    actions   = ["firehose:PutRecord", "firehose:PutRecordBatch"]
    resources = [aws_kinesis_firehose_delivery_stream.raw.arn]
  }
  statement {
    sid       = "RuleErrors"
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.dlq.arn]
  }
}

resource "aws_iam_role_policy" "iot_rule" {
  name   = "route-telemetry"
  role   = aws_iam_role.iot_rule.id
  policy = data.aws_iam_policy_document.iot_rule.json
}
