resource "aws_sqs_queue" "dlq" {
  name                      = "${local.name_prefix}-dlq"
  message_retention_seconds = 1209600

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-dlq"
  })
}

resource "aws_sqs_queue" "queue" {
  name                       = "${local.name_prefix}-queue"
  visibility_timeout_seconds = var.processor_timeout_seconds * 6
  message_retention_seconds  = 345600
  receive_wait_time_seconds  = 10

  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.dlq.arn
    maxReceiveCount     = 3
  })

  tags = merge(local.common_tags, {
    Name = "${local.name_prefix}-queue"
  })
}

data "aws_iam_policy_document" "queue_allow_s3" {
  statement {
    sid     = "AllowS3SendMessage"
    effect  = "Allow"
    actions = ["sqs:SendMessage"]

    principals {
      type        = "Service"
      identifiers = ["s3.amazonaws.com"]
    }

    resources = [aws_sqs_queue.queue.arn]

    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_s3_bucket.source.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_sqs_queue_policy" "queue_allow_s3" {
  queue_url = aws_sqs_queue.queue.id
  policy    = data.aws_iam_policy_document.queue_allow_s3.json
}

# S3 -> SQS notification (decouples upload from processing)
resource "aws_s3_bucket_notification" "source_uploads" {
  bucket = aws_s3_bucket.source.id

  queue {
    id            = "uploads-to-sqs"
    queue_arn     = aws_sqs_queue.queue.arn
    events        = ["s3:ObjectCreated:*"]
    filter_prefix = var.uploads_prefix
  }

  depends_on = [aws_sqs_queue_policy.queue_allow_s3]
}