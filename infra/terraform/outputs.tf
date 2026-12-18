output "account_id" {
  value = local.account_id
}

output "region" {
  value = var.aws_region
}

output "name_prefix" {
  value = local.name_prefix
}

output "alerts_topic_arn" {
  value = aws_sns_topic.alerts.arn
}
