resource "aws_sns_topic" "notifications" {
  name = "${local.name_prefix}-notifications"

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-notifications"
  })
}

resource "aws_sns_topic_subscription" "notifications_email" {
  count     = var.alert_email != "" ? 1 : 0
  topic_arn = aws_sns_topic.notifications.arn
  protocol  = "email"
  endpoint  = var.alert_email
}