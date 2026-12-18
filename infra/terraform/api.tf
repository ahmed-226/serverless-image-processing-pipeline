# API Gateway (HTTP API) + API Lambda (presigned upload/download)

data "archive_file" "api_zip" {
  type        = "zip"
  source_file = "${path.module}/../../src/lambdas/api/app.py"
  output_path = "${path.module}/../../build/api.zip"
}

resource "aws_cloudwatch_log_group" "api" {
  name              = "/aws/lambda/${local.name_prefix}-api"
  retention_in_days = 14
  tags              = merge(local.common_tags, { Name = "${local.name_prefix}-api-logs" })
}

# NOTE: API Lambda intentionally runs OUTSIDE the VPC.
# Presigning is local signing; DynamoDB/S3 calls use public AWS endpoints via the Lambda
# service network, so no NAT Gateway cost is needed for this function.
# Dispatcher/processor run in the custom VPC private subnets (see lambda.tf).
resource "aws_lambda_function" "api" {
  function_name    = "${local.name_prefix}-api"
  role             = aws_iam_role.lambda_api.arn
  runtime          = "python3.12"
  handler          = "app.handler"
  filename         = data.archive_file.api_zip.output_path
  source_code_hash = data.archive_file.api_zip.output_base64sha256
  timeout          = 30
  memory_size      = 256

  environment {
    variables = {
      TABLE_NAME          = aws_dynamodb_table.images.name
      SOURCE_BUCKET       = aws_s3_bucket.source.bucket
      DEST_BUCKET         = aws_s3_bucket.destination.bucket
      UPLOADS_PREFIX      = var.uploads_prefix
      PRESIGN_TTL_SECONDS = "3600"
      CLOUDFRONT_DOMAIN   = var.enable_cloudfront ? aws_cloudfront_distribution.images[0].domain_name : ""
    }
  }

  depends_on = [
    aws_iam_role_policy_attachment.api_basic_logs,
    aws_iam_role_policy.lambda_api,
    aws_cloudwatch_log_group.api
  ]

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-api" })
}

resource "aws_apigatewayv2_api" "http" {
  name          = "${local.name_prefix}-api"
  protocol_type = "HTTP"
  description   = "imgpipe presigned upload/download API"

  cors_configuration {
    allow_origins = ["*"]
    allow_methods = ["GET", "POST", "OPTIONS"]
    allow_headers = ["Content-Type", "Authorization", "X-Amz-Date", "X-Api-Key", "X-Amz-Security-Token"]
  }

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-api" })
}

resource "aws_apigatewayv2_integration" "api_lambda" {
  api_id                 = aws_apigatewayv2_api.http.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.api.invoke_arn
  integration_method     = "POST"
  payload_format_version = "2.0"
}

resource "aws_lambda_permission" "apigw_invoke_api" {
  statement_id  = "AllowAPIGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.api.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.http.execution_arn}/*/*"
}

resource "aws_apigatewayv2_route" "health" {
  api_id    = aws_apigatewayv2_api.http.id
  route_key = "GET /health"
  target    = "integrations/${aws_apigatewayv2_integration.api_lambda.id}"
}

resource "aws_apigatewayv2_route" "post_uploads" {
  api_id    = aws_apigatewayv2_api.http.id
  route_key = "POST /uploads"
  target    = "integrations/${aws_apigatewayv2_integration.api_lambda.id}"
}

resource "aws_apigatewayv2_route" "get_image" {
  api_id    = aws_apigatewayv2_api.http.id
  route_key = "GET /images/{id}"
  target    = "integrations/${aws_apigatewayv2_integration.api_lambda.id}"
}

resource "aws_apigatewayv2_route" "get_variants" {
  api_id    = aws_apigatewayv2_api.http.id
  route_key = "GET /images/{id}/variants"
  target    = "integrations/${aws_apigatewayv2_integration.api_lambda.id}"
}

resource "aws_apigatewayv2_stage" "default" {
  api_id      = aws_apigatewayv2_api.http.id
  name        = "$default"
  auto_deploy = true

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-api-default-stage" })
}
