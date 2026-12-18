# CloudFront delivery in front of destination bucket (optional, toggle-gated)
#
# BLOCKED on this account until AWS Support completes account verification:
#   AccessDenied: Your account must be verified before you can add new CloudFront resources.
# Keep enable_cloudfront=false (default) until `terraform apply -var='enable_cloudfront=true'`
# succeeds. Default delivery remains presigned S3 GET URLs.

resource "aws_cloudfront_origin_access_control" "images" {
  count = var.enable_cloudfront ? 1 : 0

  name                              = "${local.name_prefix}-dest-oac"
  description                       = "imgpipe destination bucket OAC"
  origin_access_control_origin_type = "s3"
  signing_protocol                  = "sigv4"
  signing_behavior                  = "always"
}

resource "aws_cloudfront_distribution" "images" {
  count = var.enable_cloudfront ? 1 : 0

  enabled             = true
  is_ipv6_enabled     = true
  http_version        = "http2"
  price_class         = "PriceClass_100"
  comment             = "imgpipe processed images"
  wait_for_deployment = false

  origin {
    domain_name              = aws_s3_bucket.destination.bucket_regional_domain_name
    origin_id                = "s3-destination"
    origin_access_control_id = aws_cloudfront_origin_access_control.images[0].id
  }

  default_cache_behavior {
    target_origin_id       = "s3-destination"
    viewer_protocol_policy = "redirect-to-https"
    compress               = true

    allowed_methods = ["GET", "HEAD", "OPTIONS"]
    cached_methods  = ["GET", "HEAD"]

    forwarded_values {
      query_string = false
      headers      = []

      cookies {
        forward = "none"
      }
    }

    min_ttl     = 0
    default_ttl = 3600
    max_ttl     = 86400
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    cloudfront_default_certificate = true
  }

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-images-cdn" })
}

data "aws_iam_policy_document" "destination_cloudfront" {
  count = var.enable_cloudfront ? 1 : 0

  statement {
    sid    = "AllowCloudFrontGetProcessed"
    effect = "Allow"
    actions = [
      "s3:GetObject"
    ]

    principals {
      type        = "Service"
      identifiers = ["cloudfront.amazonaws.com"]
    }

    resources = ["${aws_s3_bucket.destination.arn}/processed/*"]

    condition {
      test     = "StringEquals"
      variable = "AWS:SourceArn"
      values   = [aws_cloudfront_distribution.images[0].arn]
    }
  }
}

resource "aws_s3_bucket_policy" "destination_cloudfront" {
  count = var.enable_cloudfront ? 1 : 0

  bucket = aws_s3_bucket.destination.id
  policy = data.aws_iam_policy_document.destination_cloudfront[0].json
}
