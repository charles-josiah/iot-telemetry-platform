###############################################################################
# Optional custom domains (stable names for devices and the support API).
#
# Devices connect to mqtt.<domain> instead of the account-specific
# xxxx-ats.iot.<region>.amazonaws.com endpoint, so a region/account move is a
# DNS change, not a firmware change.
#
# DNS is hosted outside AWS, so records are created by hand from the
# `dns_records` output. Two phases:
#   1. set api_domain_name / mqtt_domain_name      -> apply -> create the ACM validation CNAMEs
#   2. once the certificate is ISSUED, set custom_domains_validated = true
#                                                  -> apply -> create the api / mqtt CNAMEs
###############################################################################

locals {
  custom_domains = compact([var.api_domain_name, var.mqtt_domain_name])
  use_custom     = length(local.custom_domains) > 0
  api_custom     = var.api_domain_name != "" && var.custom_domains_validated
  mqtt_custom    = var.mqtt_domain_name != "" && var.custom_domains_validated
}

resource "aws_acm_certificate" "custom" {
  count = local.use_custom ? 1 : 0

  domain_name               = local.custom_domains[0]
  subject_alternative_names = slice(local.custom_domains, 1, length(local.custom_domains))
  validation_method         = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

# --- Support API: https://api.<domain>
resource "aws_apigatewayv2_domain_name" "api" {
  count = local.api_custom ? 1 : 0

  domain_name = var.api_domain_name

  domain_name_configuration {
    certificate_arn = aws_acm_certificate.custom[0].arn
    endpoint_type   = "REGIONAL"
    security_policy = "TLS_1_2"
  }
}

resource "aws_apigatewayv2_api_mapping" "api" {
  count = local.api_custom ? 1 : 0

  api_id      = aws_apigatewayv2_api.support.id
  domain_name = aws_apigatewayv2_domain_name.api[0].id
  stage       = aws_apigatewayv2_stage.default.id
}

# --- Devices: mqtt.<domain>:8883 (mutual TLS unchanged, server cert from ACM)
resource "aws_iot_domain_configuration" "mqtt" {
  count = local.mqtt_custom ? 1 : 0

  name                    = "${local.name}-mqtt"
  domain_name             = var.mqtt_domain_name
  service_type            = "DATA"
  server_certificate_arns = [aws_acm_certificate.custom[0].arn]

  tls_config {
    security_policy = "IoTSecurityPolicy_TLS13_1_2_2022_10"
  }
}
