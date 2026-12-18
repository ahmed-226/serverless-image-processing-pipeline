# IAM roles for Lambda and Step Functions

data "aws_iam_policy_document" "lambda_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "states_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["states.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "lambda_api" {
  name               = "${local.name_prefix}-lambda-api-role"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume_role.json
  tags               = merge(local.common_tags, { Name = "${local.name_prefix}-lambda-api-role" })
}

resource "aws_iam_role" "lambda_dispatcher" {
  name               = "${local.name_prefix}-lambda-dispatcher-role"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume_role.json
  tags               = merge(local.common_tags, { Name = "${local.name_prefix}-lambda-dispatcher-role" })
}

resource "aws_iam_role" "lambda_processor" {
  name               = "${local.name_prefix}-lambda-processor-role"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume_role.json
  tags               = merge(local.common_tags, { Name = "${local.name_prefix}-lambda-processor-role" })
}

resource "aws_iam_role" "step_functions" {
  name               = "${local.name_prefix}-sfn-role"
  assume_role_policy = data.aws_iam_policy_document.states_assume_role.json
  tags               = merge(local.common_tags, { Name = "${local.name_prefix}-sfn-role" })
}

# Basic logging for all Lambdas
resource "aws_iam_role_policy_attachment" "api_basic_logs" {
  role       = aws_iam_role.lambda_api.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy_attachment" "dispatcher_basic_logs" {
  role       = aws_iam_role.lambda_dispatcher.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy_attachment" "processor_basic_logs" {
  role       = aws_iam_role.lambda_processor.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

# VPC ENI permissions for Lambdas that will run inside the custom VPC (dispatcher/processor).
resource "aws_iam_role_policy_attachment" "dispatcher_vpc_access" {
  role       = aws_iam_role.lambda_dispatcher.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

resource "aws_iam_role_policy_attachment" "processor_vpc_access" {
  role       = aws_iam_role.lambda_processor.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

# API Lambda: presign/put metadata/read status. Presigned URL generation is local,
# but the role needs S3/DynamoDB permissions for any server-side checks/reads/writes we perform.
data "aws_iam_policy_document" "lambda_api" {
  statement {
    sid    = "PutSourceUploads"
    effect = "Allow"
    actions = [
      "s3:PutObject",
      "s3:AbortMultipartUpload"
    ]
    resources = ["${aws_s3_bucket.source.arn}/${var.uploads_prefix}*"]
  }

  statement {
    sid    = "ReadProcessedObjects"
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:HeadObject"
    ]
    resources = ["${aws_s3_bucket.destination.arn}/processed/*"]
  }

  statement {
    sid    = "ReadWriteImageMetadata"
    effect = "Allow"
    actions = [
      "dynamodb:GetItem",
      "dynamodb:PutItem",
      "dynamodb:UpdateItem",
      "dynamodb:Query"
    ]
    resources = [aws_dynamodb_table.images.arn]
  }
}

resource "aws_iam_role_policy" "lambda_api" {
  name   = "${local.name_prefix}-lambda-api-policy"
  role   = aws_iam_role.lambda_api.id
  policy = data.aws_iam_policy_document.lambda_api.json
}

# Dispatcher Lambda: consume SQS messages and start Step Functions execution.
data "aws_iam_policy_document" "lambda_dispatcher" {
  statement {
    sid    = "ConsumeQueue"
    effect = "Allow"
    actions = [
      "sqs:ReceiveMessage",
      "sqs:DeleteMessage",
      "sqs:GetQueueAttributes",
      "sqs:ChangeMessageVisibility"
    ]
    resources = [aws_sqs_queue.queue.arn]
  }

  statement {
    sid    = "StartWorkflow"
    effect = "Allow"
    actions = [
      "states:StartExecution"
    ]
    # Scoped to project state machines by name prefix.
    resources = ["arn:aws:states:${var.aws_region}:${local.account_id}:stateMachine:${local.name_prefix}-*"]
  }

  statement {
    sid    = "UpdateImageStatus"
    effect = "Allow"
    actions = [
      "dynamodb:UpdateItem",
      "dynamodb:GetItem"
    ]
    resources = [aws_dynamodb_table.images.arn]
  }
}

resource "aws_iam_role_policy" "lambda_dispatcher" {
  name   = "${local.name_prefix}-lambda-dispatcher-policy"
  role   = aws_iam_role.lambda_dispatcher.id
  policy = data.aws_iam_policy_document.lambda_dispatcher.json
}

# Processor Lambda: read source, write destination (tmp+processed), update metadata, publish notifications.
data "aws_iam_policy_document" "lambda_processor" {
  statement {
    sid    = "ReadSourceObjects"
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:HeadObject"
    ]
    resources = ["${aws_s3_bucket.source.arn}/${var.uploads_prefix}*"]
  }

  statement {
    sid    = "ReadWriteDestinationObjects"
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:HeadObject",
      "s3:PutObject",
      "s3:AbortMultipartUpload"
    ]
    resources = [
      "${aws_s3_bucket.destination.arn}/processed/*",
      "${aws_s3_bucket.destination.arn}/tmp/*"
    ]
  }

  statement {
    sid    = "WriteImageMetadata"
    effect = "Allow"
    actions = [
      "dynamodb:PutItem",
      "dynamodb:UpdateItem",
      "dynamodb:GetItem"
    ]
    resources = [aws_dynamodb_table.images.arn]
  }

  statement {
    sid    = "PublishNotifications"
    effect = "Allow"
    actions = [
      "sns:Publish"
    ]
    resources = [aws_sns_topic.notifications.arn]
  }
}

resource "aws_iam_role_policy" "lambda_processor" {
  name   = "${local.name_prefix}-lambda-processor-policy"
  role   = aws_iam_role.lambda_processor.id
  policy = data.aws_iam_policy_document.lambda_processor.json
}

# Step Functions role: invoke only project Lambda functions (tightened by name prefix).
data "aws_iam_policy_document" "step_functions" {
  statement {
    sid    = "InvokeProjectLambdas"
    effect = "Allow"
    actions = [
      "lambda:InvokeFunction"
    ]
    resources = [
      "arn:aws:lambda:${var.aws_region}:${local.account_id}:function:${local.name_prefix}-*",
      "arn:aws:lambda:${var.aws_region}:${local.account_id}:function:${local.name_prefix}-*:*"
    ]
  }
}

resource "aws_iam_role_policy" "step_functions" {
  name   = "${local.name_prefix}-sfn-policy"
  role   = aws_iam_role.step_functions.id
  policy = data.aws_iam_policy_document.step_functions.json
}