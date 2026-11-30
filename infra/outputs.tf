output "iot_endpoint" {
  description = "Host devices connect to (MQTT over TLS, port 8883): the custom domain when enabled, else the AWS IoT ATS endpoint."
  value       = local.mqtt_custom ? var.mqtt_domain_name : data.aws_iot_endpoint.ats.endpoint_address
}

output "iot_endpoint_aws" {
  value = data.aws_iot_endpoint.ats.endpoint_address
}

output "telemetry_topic_prefix" {
  value = var.telemetry_topic_prefix
}

output "device_certificates_pem" {
  description = "Signed device certificates. Public material, but the provider flags the attribute as sensitive. Written to certs/<id>/device.crt by scripts/fetch-device-certs.sh."
  value       = { for id, cert in aws_iot_certificate.device : id => cert.certificate_pem }
  sensitive   = true
}

output "api_url" {
  description = "Support API base URL (custom domain when enabled). Call GET <api_url>/devices/<id> with SigV4."
  value       = local.api_custom ? "https://${var.api_domain_name}" : trimsuffix(aws_apigatewayv2_api.support.api_endpoint, "/")
}

output "api_url_aws" {
  value = trimsuffix(aws_apigatewayv2_api.support.api_endpoint, "/")
}

output "dns_records" {
  description = "Records to create at the external DNS provider (ClouDNS). Validation first; api/mqtt after phase 2."
  value = concat(
    [for o in(local.use_custom ? aws_acm_certificate.custom[0].domain_validation_options : []) : {
      purpose = "acm-validation (${o.domain_name})"
      name    = trimsuffix(o.resource_record_name, ".")
      type    = o.resource_record_type
      value   = trimsuffix(o.resource_record_value, ".")
    }],
    local.api_custom ? [{
      purpose = "support API"
      name    = var.api_domain_name
      type    = "CNAME"
      value   = aws_apigatewayv2_domain_name.api[0].domain_name_configuration[0].target_domain_name
    }] : [],
    local.mqtt_custom ? [{
      purpose = "device MQTT endpoint"
      name    = var.mqtt_domain_name
      type    = "CNAME"
      value   = data.aws_iot_endpoint.ats.endpoint_address
    }] : [],
  )
}

output "ingest_function_name" {
  value = aws_lambda_function.ingest.function_name
}

output "table_name" {
  value = aws_dynamodb_table.telemetry.name
}

output "raw_bucket" {
  value = aws_s3_bucket.raw.bucket
}

output "dlq_url" {
  value = aws_sqs_queue.dlq.url
}

output "support_group" {
  description = "Add support engineers (IAM users) to this group to grant API access."
  value       = aws_iam_group.support.name
}

output "dashboard_url" {
  value = "https://${local.region}.console.aws.amazon.com/cloudwatch/home?region=${local.region}#dashboards/dashboard/${local.name}"
}
