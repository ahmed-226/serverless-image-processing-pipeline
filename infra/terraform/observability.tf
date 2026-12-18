# Observability (CloudWatch alarms, Step Functions logging, dashboard)

resource "aws_cloudwatch_log_group" "sfn" {
  name              = "/aws/stepfunctions/${local.name_prefix}-workflow"
  retention_in_days = 14
  tags              = merge(local.common_tags, { Name = "${local.name_prefix}-sfn-logs" })
}

data "aws_iam_policy_document" "sfn_logging" {
  # Step Functions validates the role against "*" for log-delivery actions
  # (documented AWS example policy). Scoping these to the log-group ARN fails
  # UpdateStateMachine with "not authorized to access the Log Destination"
  # (verified live). Role is dedicated to this state machine.
  statement {
    sid    = "StepFunctionsLogging"
    effect = "Allow"
    actions = [
      "logs:CreateLogDelivery",
      "logs:CreateLogStream",
      "logs:DeleteLogDelivery",
      "logs:DescribeLogGroups",
      "logs:DescribeLogStreams",
      "logs:GetLogDelivery",
      "logs:ListLogDeliveries",
      "logs:PutLogEvents",
      "logs:PutResourcePolicy",
      "logs:UpdateLogDelivery"
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "sfn_logging" {
  name   = "${local.name_prefix}-sfn-logging-policy"
  role   = aws_iam_role.step_functions.id
  policy = data.aws_iam_policy_document.sfn_logging.json
}

# Allow CloudWatch alarms to publish to the alerts SNS topic (email subscription).
data "aws_iam_policy_document" "alerts_topic_cloudwatch" {
  statement {
    sid    = "AllowCloudWatchAlarmsPublish"
    effect = "Allow"
    actions = [
      "sns:Publish"
    ]

    principals {
      type        = "Service"
      identifiers = ["cloudwatch.amazonaws.com"]
    }

    resources = [aws_sns_topic.alerts.arn]

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_sns_topic_policy" "alerts_cloudwatch" {
  arn    = aws_sns_topic.alerts.arn
  policy = data.aws_iam_policy_document.alerts_topic_cloudwatch.json
}

resource "aws_cloudwatch_metric_alarm" "dlq_messages" {
  alarm_name          = "${local.name_prefix}-dlq-messages"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  evaluation_periods  = 1
  metric_name         = "ApproximateNumberOfMessagesVisible"
  namespace           = "AWS/SQS"
  period              = 60
  statistic           = "Maximum"
  threshold           = 1
  treat_missing_data  = "notBreaching"
  alarm_description   = "One or more messages are in imgpipe DLQ (failed maxReceiveCount redrive)"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = []
  dimensions = {
    QueueName = aws_sqs_queue.dlq.name
  }
  tags = merge(local.common_tags, { Name = "${local.name_prefix}-dlq-alarm" })
}

resource "aws_cloudwatch_metric_alarm" "api_errors" {
  alarm_name          = "${local.name_prefix}-api-errors"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  evaluation_periods  = 1
  metric_name         = "Errors"
  namespace           = "AWS/Lambda"
  period              = 60
  statistic           = "Maximum"
  threshold           = 1
  treat_missing_data  = "notBreaching"
  alarm_description   = "imgpipe-dev-api Lambda reported Errors"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  dimensions = {
    FunctionName = aws_lambda_function.api.function_name
  }
  tags = merge(local.common_tags, { Name = "${local.name_prefix}-api-errors-alarm" })
}

resource "aws_cloudwatch_metric_alarm" "dispatcher_errors" {
  alarm_name          = "${local.name_prefix}-dispatcher-errors"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  evaluation_periods  = 1
  metric_name         = "Errors"
  namespace           = "AWS/Lambda"
  period              = 60
  statistic           = "Maximum"
  threshold           = 1
  treat_missing_data  = "notBreaching"
  alarm_description   = "imgpipe-dev-dispatcher Lambda reported Errors"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  dimensions = {
    FunctionName = aws_lambda_function.dispatcher.function_name
  }
  tags = merge(local.common_tags, { Name = "${local.name_prefix}-dispatcher-errors-alarm" })
}

resource "aws_cloudwatch_metric_alarm" "processor_errors" {
  alarm_name          = "${local.name_prefix}-processor-errors"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  evaluation_periods  = 1
  metric_name         = "Errors"
  namespace           = "AWS/Lambda"
  period              = 60
  statistic           = "Maximum"
  threshold           = 1
  treat_missing_data  = "notBreaching"
  alarm_description   = "imgpipe-dev-processor Lambda reported Errors"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  dimensions = {
    FunctionName = aws_lambda_function.processor.function_name
  }
  tags = merge(local.common_tags, { Name = "${local.name_prefix}-processor-errors-alarm" })
}

resource "aws_cloudwatch_metric_alarm" "workflow_executions_failed" {
  alarm_name          = "${local.name_prefix}-workflow-executions-failed"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  evaluation_periods  = 1
  metric_name         = "ExecutionsFailed"
  namespace           = "AWS/States"
  period              = 300
  statistic           = "Sum"
  threshold           = 1
  treat_missing_data  = "notBreaching"
  alarm_description   = "imgpipe-dev-workflow Step Functions execution failed"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  dimensions = {
    StateMachineArn = aws_sfn_state_machine.pipeline.arn
  }
  tags = merge(local.common_tags, { Name = "${local.name_prefix}-workflow-failed-alarm" })
}

resource "aws_cloudwatch_dashboard" "imgpipe" {
  dashboard_name = "${local.name_prefix}-overview"

  dashboard_body = jsonencode({
    widgets = [
      {
        type   = "metric"
        x      = 0
        y      = 0
        width  = 12
        height = 6
        properties = {
          title   = "SQS queue + DLQ visible messages"
          region  = var.aws_region
          view    = "timeSeries"
          stacked = false
          metrics = [
            ["AWS/SQS", "ApproximateNumberOfMessagesVisible", "QueueName", aws_sqs_queue.queue.name],
            ["AWS/SQS", "ApproximateNumberOfMessagesVisible", "QueueName", aws_sqs_queue.dlq.name],
          ]
          period = 60
          stat   = "Maximum"
        }
      },
      {
        type   = "metric"
        x      = 12
        y      = 0
        width  = 12
        height = 6
        properties = {
          title   = "Lambda Errors"
          region  = var.aws_region
          view    = "timeSeries"
          stacked = false
          metrics = [
            ["AWS/Lambda", "Errors", "FunctionName", aws_lambda_function.api.function_name],
            ["AWS/Lambda", "Errors", "FunctionName", aws_lambda_function.dispatcher.function_name],
            ["AWS/Lambda", "Errors", "FunctionName", aws_lambda_function.processor.function_name],
          ]
          period = 60
          stat   = "Maximum"
        }
      },
      {
        type   = "metric"
        x      = 0
        y      = 6
        width  = 12
        height = 6
        properties = {
          title   = "Step Functions Executions Started / Failed"
          region  = var.aws_region
          view    = "timeSeries"
          stacked = false
          metrics = [
            ["AWS/States", "ExecutionsStarted", "StateMachineArn", aws_sfn_state_machine.pipeline.arn],
            ["AWS/States", "ExecutionsFailed", "StateMachineArn", aws_sfn_state_machine.pipeline.arn],
            ["AWS/States", "ExecutionsSucceeded", "StateMachineArn", aws_sfn_state_machine.pipeline.arn],
          ]
          period = 300
          stat   = "Sum"
        }
      },
    ]
  })
}
