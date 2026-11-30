output "iot_endpoint" {
  description = "AWS IoT Core ATS data endpoint (MQTT over TLS, port 8883)."
  value       = data.aws_iot_endpoint.ats.endpoint_address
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
  description = "Support API base URL. Call GET <api_url>/devices/<id> with SigV4."
  value       = trimsuffix(aws_apigatewayv2_api.support.api_endpoint, "/")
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
