variable "aws_region" {
  description = "AWS region for all regional resources."
  type        = string
  default     = "eu-north-1"
}

variable "project_name" {
  description = "Project slug used in resource names/tags."
  type        = string
  default     = "imgpipe"
}

variable "environment" {
  description = "Deployment environment."
  type        = string
  default     = "dev"
}

variable "owner" {
  description = "Owner tag value."
  type        = string
  default     = "devops-learner"
}

variable "vpc_cidr" {
  description = "CIDR block for the project VPC."
  type        = string
  default     = "10.20.0.0/16"
}

variable "azs" {
  description = "Two AZs for subnets."
  type        = list(string)
  default     = ["eu-north-1a", "eu-north-1b"]
}

variable "public_subnet_cidrs" {
  description = "Public subnet CIDRs (one per AZ)."
  type        = list(string)
  default     = ["10.20.0.0/24", "10.20.1.0/24"]
}

variable "private_subnet_cidrs" {
  description = "Private subnet CIDRs (one per AZ)."
  type        = list(string)
  default     = ["10.20.10.0/24", "10.20.11.0/24"]
}

variable "enable_nat_gateway" {
  description = "Create NAT Gateway for private subnet egress. Billable: disable/destroy when not testing."
  type        = bool
  default     = true
}

variable "enable_sqs_vpce" {
  description = "Optional SQS interface endpoint lab (billable per hour/AZ). Keep false by default."
  type        = bool
  default     = false
}

variable "alert_email" {
  description = "Email for budget/SNS alerts. Leave empty to skip subscription creation."
  type        = string
  default     = ""
}

variable "monthly_budget_limit_usd" {
  description = "Monthly AWS budget limit in USD."
  type        = string
  default     = "5"
}

variable "uploads_prefix" {
  description = "S3 key prefix for raw uploads."
  type        = string
  default     = "uploads/"
}

variable "processor_timeout_seconds" {
  description = "Expected max processor Lambda timeout (seconds), used to set SQS visibility timeout >= 6x."
  type        = number
  default     = 60
}

variable "enable_cloudfront" {
  description = "Create a CloudFront distribution in front of the destination bucket. Disabled by default; enable to serve processed images through CloudFront instead of pre-signed URLs."
  type        = bool
  default     = false
}
