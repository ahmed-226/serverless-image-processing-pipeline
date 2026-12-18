# Processing Lambdas + Step Functions workflow

data "archive_file" "dispatcher_zip" {
  type        = "zip"
  source_file = "${path.module}/../../src/lambdas/dispatcher/app.py"
  output_path = "${path.module}/../../build/dispatcher.zip"
}

data "archive_file" "processor_zip" {
  type        = "zip"
  source_file = "${path.module}/../../src/lambdas/processor/app.py"
  output_path = "${path.module}/../../build/processor.zip"
}

locals {
  lambda_common_env = {
    TABLE_NAME          = aws_dynamodb_table.images.name
    SOURCE_BUCKET       = aws_s3_bucket.source.bucket
    DEST_BUCKET         = aws_s3_bucket.destination.bucket
    SNS_TOPIC_ARN       = aws_sns_topic.notifications.arn
    PRESIGN_TTL_SECONDS = "3600"
    WATERMARK_TEXT      = "imgpipe"
  }
}

resource "aws_cloudwatch_log_group" "dispatcher" {
  name              = "/aws/lambda/${local.name_prefix}-dispatcher"
  retention_in_days = 14
  tags              = merge(local.common_tags, { Name = "${local.name_prefix}-dispatcher-logs" })
}

resource "aws_cloudwatch_log_group" "processor" {
  name              = "/aws/lambda/${local.name_prefix}-processor"
  retention_in_days = 14
  tags              = merge(local.common_tags, { Name = "${local.name_prefix}-processor-logs" })
}

resource "aws_lambda_function" "dispatcher" {
  function_name    = "${local.name_prefix}-dispatcher"
  role             = aws_iam_role.lambda_dispatcher.arn
  runtime          = "python3.12"
  handler          = "app.handler"
  filename         = data.archive_file.dispatcher_zip.output_path
  source_code_hash = data.archive_file.dispatcher_zip.output_base64sha256
  timeout          = 30
  memory_size      = 256

  environment {
    variables = merge(local.lambda_common_env, {
      STATE_MACHINE_ARN = aws_sfn_state_machine.pipeline.arn
    })
  }

  vpc_config {
    subnet_ids         = aws_subnet.private[*].id
    security_group_ids = [aws_security_group.lambda.id]
  }

  depends_on = [
    aws_iam_role_policy_attachment.dispatcher_basic_logs,
    aws_iam_role_policy_attachment.dispatcher_vpc_access,
    aws_iam_role_policy.lambda_dispatcher,
    aws_cloudwatch_log_group.dispatcher
  ]

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-dispatcher" })
}

resource "aws_lambda_function" "processor" {
  function_name    = "${local.name_prefix}-processor"
  role             = aws_iam_role.lambda_processor.arn
  runtime          = "python3.12"
  handler          = "app.handler"
  filename         = data.archive_file.processor_zip.output_path
  source_code_hash = data.archive_file.processor_zip.output_base64sha256
  timeout          = var.processor_timeout_seconds
  memory_size      = 1024
  layers           = [aws_lambda_layer_version.pillow.arn]

  environment {
    variables = local.lambda_common_env
  }

  vpc_config {
    subnet_ids         = aws_subnet.private[*].id
    security_group_ids = [aws_security_group.lambda.id]
  }

  depends_on = [
    aws_iam_role_policy_attachment.processor_basic_logs,
    aws_iam_role_policy_attachment.processor_vpc_access,
    aws_iam_role_policy.lambda_processor,
    aws_cloudwatch_log_group.processor
  ]

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-processor" })
}

# SQS -> Lambda dispatcher
resource "aws_lambda_event_source_mapping" "sqs_dispatcher" {
  event_source_arn                   = aws_sqs_queue.queue.arn
  function_name                      = aws_lambda_function.dispatcher.arn
  batch_size                         = 5
  maximum_batching_window_in_seconds = 5
  function_response_types            = ["ReportBatchItemFailures"]
  enabled                            = true
}

# Step Functions workflow
resource "aws_sfn_state_machine" "pipeline" {
  name     = "${local.name_prefix}-workflow"
  role_arn = aws_iam_role.step_functions.arn
  type     = "STANDARD"

  logging_configuration {
    level                  = "ERROR"
    include_execution_data = true
    log_destination        = "${aws_cloudwatch_log_group.sfn.arn}:*"
  }

  definition = jsonencode({
    Comment = "imgpipe validate -> resize -> watermark -> store -> notify"
    StartAt = "Validate"
    States = {
      Validate = {
        Type     = "Task"
        Resource = "arn:aws:states:::lambda:invoke"
        Parameters = {
          FunctionName = aws_lambda_function.processor.arn
          Payload = {
            "task"      = "validate"
            "payload.$" = "$"
          }
        }
        ResultSelector = {
          "payload.$" = "$.Payload"
        }
        ResultPath = "$"
        OutputPath = "$.payload"
        Retry = [
          {
            ErrorEquals     = ["Lambda.ServiceException", "Lambda.AWSLambdaException", "Lambda.SdkClientException", "Lambda.TooManyRequestsException"]
            IntervalSeconds = 2
            MaxAttempts     = 2
            BackoffRate     = 2
          }
        ]
        Catch = [
          {
            ErrorEquals = ["States.ALL"]
            ResultPath  = "$.errorInfo"
            Next        = "MarkFailed"
          }
        ]
        Next = "Resize"
      }
      Resize = {
        Type     = "Task"
        Resource = "arn:aws:states:::lambda:invoke"
        Parameters = {
          FunctionName = aws_lambda_function.processor.arn
          Payload = {
            "task"      = "resize"
            "payload.$" = "$"
          }
        }
        ResultSelector = { "payload.$" = "$.Payload" }
        ResultPath     = "$"
        OutputPath     = "$.payload"
        Retry = [
          {
            ErrorEquals     = ["Lambda.ServiceException", "Lambda.AWSLambdaException", "Lambda.SdkClientException", "Lambda.TooManyRequestsException"]
            IntervalSeconds = 2
            MaxAttempts     = 2
            BackoffRate     = 2
          }
        ]
        Catch = [
          {
            ErrorEquals = ["States.ALL"]
            ResultPath  = "$.errorInfo"
            Next        = "MarkFailed"
          }
        ]
        Next = "Watermark"
      }
      Watermark = {
        Type     = "Task"
        Resource = "arn:aws:states:::lambda:invoke"
        Parameters = {
          FunctionName = aws_lambda_function.processor.arn
          Payload = {
            "task"      = "watermark"
            "payload.$" = "$"
          }
        }
        ResultSelector = { "payload.$" = "$.Payload" }
        ResultPath     = "$"
        OutputPath     = "$.payload"
        Retry = [
          {
            ErrorEquals     = ["Lambda.ServiceException", "Lambda.AWSLambdaException", "Lambda.SdkClientException", "Lambda.TooManyRequestsException"]
            IntervalSeconds = 2
            MaxAttempts     = 2
            BackoffRate     = 2
          }
        ]
        Catch = [
          {
            ErrorEquals = ["States.ALL"]
            ResultPath  = "$.errorInfo"
            Next        = "MarkFailed"
          }
        ]
        Next = "Store"
      }
      Store = {
        Type     = "Task"
        Resource = "arn:aws:states:::lambda:invoke"
        Parameters = {
          FunctionName = aws_lambda_function.processor.arn
          Payload = {
            "task"      = "store"
            "payload.$" = "$"
          }
        }
        ResultSelector = { "payload.$" = "$.Payload" }
        ResultPath     = "$"
        OutputPath     = "$.payload"
        Retry = [
          {
            ErrorEquals     = ["Lambda.ServiceException", "Lambda.AWSLambdaException", "Lambda.SdkClientException", "Lambda.TooManyRequestsException"]
            IntervalSeconds = 2
            MaxAttempts     = 2
            BackoffRate     = 2
          }
        ]
        Catch = [
          {
            ErrorEquals = ["States.ALL"]
            ResultPath  = "$.errorInfo"
            Next        = "MarkFailed"
          }
        ]
        Next = "NotifySuccess"
      }
      NotifySuccess = {
        Type     = "Task"
        Resource = "arn:aws:states:::lambda:invoke"
        Parameters = {
          FunctionName = aws_lambda_function.processor.arn
          Payload = {
            "task"      = "notify_success"
            "payload.$" = "$"
          }
        }
        ResultSelector = { "payload.$" = "$.Payload" }
        ResultPath     = "$"
        OutputPath     = "$.payload"
        Retry = [
          {
            ErrorEquals     = ["Lambda.ServiceException", "Lambda.AWSLambdaException", "Lambda.SdkClientException", "Lambda.TooManyRequestsException"]
            IntervalSeconds = 2
            MaxAttempts     = 2
            BackoffRate     = 2
          }
        ]
        End = true
      }
      MarkFailed = {
        Type     = "Task"
        Resource = "arn:aws:states:::lambda:invoke"
        Parameters = {
          FunctionName = aws_lambda_function.processor.arn
          Payload = {
            "task" = "mark_failed"
            "payload" = {
              "imageId.$" = "$.imageId"
              "bucket.$"  = "$.bucket"
              "key.$"     = "$.key"
              "error.$"   = "$.errorInfo.Error"
              "cause.$"   = "$.errorInfo.Cause"
            }
          }
        }
        ResultSelector = { "payload.$" = "$.Payload" }
        ResultPath     = "$"
        OutputPath     = "$.payload"
        End            = true
      }
    }
  })

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-workflow" })

  # Serialize: logging policy must exist before SFN validates the log destination.
  depends_on = [aws_iam_role_policy.sfn_logging]
}