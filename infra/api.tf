###############################################################################
# Support API: HTTP API + IAM (SigV4) authorization -> read-only Lambda.
#
# IAM auth means no shared API key to leak: access is granted per person/role
# through the "support" IAM policy below, and every call is attributable.
###############################################################################

data "archive_file" "api" {
  type        = "zip"
  source_file = "${path.module}/../src/api/handler.py"
  output_path = "${path.module}/build/api.zip"
}

resource "aws_cloudwatch_log_group" "api_lambda" {
  name              = "/aws/lambda/${local.name}-api"
  retention_in_days = var.log_retention_days
}

resource "aws_iam_role" "api" {
  name                 = "${local.name}-api"
  assume_role_policy   = data.aws_iam_policy_document.lambda_assume.json
  permissions_boundary = local.workload_boundary_arn
}

data "aws_iam_policy_document" "api" {
  statement {
    sid       = "Logs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.api_lambda.arn}:*"]
  }
  statement {
    sid       = "ReadTelemetry"
    actions   = ["dynamodb:GetItem", "dynamodb:Query"]
    resources = [aws_dynamodb_table.telemetry.arn]
  }
}

resource "aws_iam_role_policy" "api" {
  name   = "api-read"
  role   = aws_iam_role.api.id
  policy = data.aws_iam_policy_document.api.json
}

resource "aws_lambda_function" "api" {
  function_name    = "${local.name}-api"
  description      = "Support API: current state + recent history of one device"
  role             = aws_iam_role.api.arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "handler.lambda_handler"
  filename         = data.archive_file.api.output_path
  source_code_hash = data.archive_file.api.output_base64sha256
  memory_size      = 128
  timeout          = 5

  environment {
    variables = {
      TABLE_NAME             = aws_dynamodb_table.telemetry.name
      HISTORY_RETENTION_DAYS = tostring(var.history_retention_days)
    }
  }

  depends_on = [aws_cloudwatch_log_group.api_lambda, aws_iam_role_policy.api]
}

resource "aws_apigatewayv2_api" "support" {
  name          = "${local.name}-support"
  protocol_type = "HTTP"
  description   = "Internal support API for thermostat telemetry"
}

resource "aws_apigatewayv2_integration" "device" {
  api_id                 = aws_apigatewayv2_api.support.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.api.invoke_arn
  payload_format_version = "2.0"
  timeout_milliseconds   = 5000
}

resource "aws_apigatewayv2_route" "get_device" {
  api_id             = aws_apigatewayv2_api.support.id
  route_key          = "GET /devices/{deviceId}"
  target             = "integrations/${aws_apigatewayv2_integration.device.id}"
  authorization_type = "AWS_IAM"
}

resource "aws_cloudwatch_log_group" "api_access" {
  name              = "/aws/apigateway/${local.name}-support"
  retention_in_days = var.log_retention_days
}

resource "aws_apigatewayv2_stage" "default" {
  api_id      = aws_apigatewayv2_api.support.id
  name        = "$default"
  auto_deploy = true

  default_route_settings {
    throttling_rate_limit    = var.api_throttle_rate
    throttling_burst_limit   = var.api_throttle_burst
    detailed_metrics_enabled = true
  }

  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.api_access.arn
    format = jsonencode({
      requestId      = "$context.requestId"
      ip             = "$context.identity.sourceIp"
      caller         = "$context.identity.userArn"
      routeKey       = "$context.routeKey"
      path           = "$context.path"
      status         = "$context.status"
      latencyMs      = "$context.responseLatency"
      integrationErr = "$context.integrationErrorMessage"
    })
  }
}

resource "aws_lambda_permission" "apigw" {
  statement_id  = "AllowSupportApiInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.api.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.support.execution_arn}/*/GET/devices/*"
}

###############################################################################
# People: least-privilege access for the support team.
# Members of this group can call GET /devices/{id} and nothing else.
###############################################################################

data "aws_iam_policy_document" "support_invoke" {
  statement {
    sid       = "InvokeSupportApi"
    actions   = ["execute-api:Invoke"]
    resources = ["${aws_apigatewayv2_api.support.execution_arn}/*/GET/devices/*"]
  }
}

resource "aws_iam_policy" "support_invoke" {
  name        = "${local.name}-support-api-invoke"
  description = "Read-only access to the thermostat support API"
  policy      = data.aws_iam_policy_document.support_invoke.json
}

resource "aws_iam_group" "support" {
  name = "${local.name}-support"
}

resource "aws_iam_group_policy_attachment" "support" {
  group      = aws_iam_group.support.name
  policy_arn = aws_iam_policy.support_invoke.arn
}
