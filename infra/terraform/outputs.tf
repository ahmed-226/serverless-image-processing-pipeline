output "account_id" {
  value = local.account_id
}

output "region" {
  value = var.aws_region
}

output "name_prefix" {
  value = local.name_prefix
}

output "vpc_id" {
  value = aws_vpc.main.id
}

output "public_subnet_ids" {
  value = aws_subnet.public[*].id
}

output "private_subnet_ids" {
  value = aws_subnet.private[*].id
}

output "lambda_security_group_id" {
  value = aws_security_group.lambda.id
}

output "private_route_table_id" {
  value = aws_route_table.private.id
}

output "s3_gateway_endpoint_id" {
  value = aws_vpc_endpoint.s3.id
}

output "dynamodb_gateway_endpoint_id" {
  value = aws_vpc_endpoint.dynamodb.id
}

output "nat_gateway_id" {
  value       = try(aws_nat_gateway.main[0].id, null)
  description = "Null when enable_nat_gateway=false (cost-saving default)."
}

output "sqs_interface_endpoint_id" {
  value       = try(aws_vpc_endpoint.sqs[0].id, null)
  description = "Null when enable_sqs_vpce=false."
}

output "source_bucket_name" {
  value = aws_s3_bucket.source.bucket
}

output "destination_bucket_name" {
  value = aws_s3_bucket.destination.bucket
}

output "sqs_queue_url" {
  value = aws_sqs_queue.queue.id
}

output "sqs_queue_arn" {
  value = aws_sqs_queue.queue.arn
}

output "sqs_dlq_url" {
  value = aws_sqs_queue.dlq.id
}

output "sqs_dlq_arn" {
  value = aws_sqs_queue.dlq.arn
}

output "dynamodb_table_name" {
  value = aws_dynamodb_table.images.name
}

output "notifications_topic_arn" {
  value = aws_sns_topic.notifications.arn
}

output "alerts_topic_arn" {
  value = aws_sns_topic.alerts.arn
}

output "lambda_api_role_arn" {
  value = aws_iam_role.lambda_api.arn
}

output "lambda_dispatcher_role_arn" {
  value = aws_iam_role.lambda_dispatcher.arn
}

output "lambda_processor_role_arn" {
  value = aws_iam_role.lambda_processor.arn
}

output "step_functions_role_arn" {
  value = aws_iam_role.step_functions.arn
}

output "pillow_layer_arn" {
  value = aws_lambda_layer_version.pillow.arn
}

output "dispatcher_lambda_name" {
  value = aws_lambda_function.dispatcher.function_name
}

output "processor_lambda_name" {
  value = aws_lambda_function.processor.function_name
}

output "state_machine_arn" {
  value = aws_sfn_state_machine.pipeline.arn
}

output "api_lambda_name" {
  value = aws_lambda_function.api.function_name
}

output "api_endpoint" {
  value = aws_apigatewayv2_api.http.api_endpoint
}

output "cloudfront_distribution_id" {
  value       = try(aws_cloudfront_distribution.images[0].id, null)
  description = "Null while enable_cloudfront=false (blocked/needs verification)."
}

output "cloudfront_domain_name" {
  value       = try(aws_cloudfront_distribution.images[0].domain_name, null)
  description = "Null while enable_cloudfront=false."
}

output "cloudfront_arn" {
  value       = try(aws_cloudfront_distribution.images[0].arn, null)
  description = "Null while enable_cloudfront=false."
}
