###############################################################################
# main.tf — Secure Serverless API
# Target scanners: Checkov (all severities), Trivy (all severities)
###############################################################################

terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project   = "serverless-api"
      ManagedBy = "terraform"
    }
  }
}

###############################################################################
# Variables
###############################################################################

variable "aws_region" {
  description = "AWS region to deploy resources"
  type        = string
  default     = "us-east-1"
}

variable "allowed_cors_origin" {
  description = "Exact origin allowed by CORS — no wildcards (e.g. https://app.example.com)"
  type        = string
}

variable "vpc_id" {
  description = "VPC ID in which the Lambda function will run"
  type        = string
}

variable "private_subnet_ids" {
  description = "List of private subnet IDs for the Lambda VPC configuration"
  type        = list(string)
}

###############################################################################
# Data Sources
###############################################################################

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# Placeholder function archive — replace with a signed artifact in production.
data "archive_file" "lambda" {
  type        = "zip"
  output_path = "${path.module}/lambda_placeholder.zip"

  source {
    content  = <<-EOT
      def handler(event, context):
          return {"statusCode": 200, "body": "OK"}
    EOT
    filename = "handler.py"
  }
}

###############################################################################
# KMS — Three purpose-scoped Customer-Managed Keys
# CKV_AWS_7 / AVD-AWS-0006 — key rotation enabled on every CMK
###############################################################################

# ── Main CMK (Lambda env-vars + DynamoDB) ─────────────────────────────────

resource "aws_kms_key" "main" {
  description             = "CMK for Lambda environment variables and DynamoDB table"
  deletion_window_in_days = 30
  enable_key_rotation     = true
  multi_region            = false

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "RootFullAccess"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        Sid       = "LambdaService"
        Effect    = "Allow"
        Principal = { Service = "lambda.amazonaws.com" }
        Action    = ["kms:Decrypt", "kms:GenerateDataKey"]
        Resource  = "*"
      },
      {
        Sid       = "DynamoDBService"
        Effect    = "Allow"
        Principal = { Service = "dynamodb.amazonaws.com" }
        Action    = ["kms:Decrypt", "kms:GenerateDataKey", "kms:DescribeKey"]
        Resource  = "*"
      }
    ]
  })
}

resource "aws_kms_alias" "main" {
  name          = "alias/serverless-api-main"
  target_key_id = aws_kms_key.main.key_id
}

# ── Logs CMK (CloudWatch Log Groups) ──────────────────────────────────────

resource "aws_kms_key" "logs" {
  description             = "CMK for CloudWatch Logs encryption"
  deletion_window_in_days = 30
  enable_key_rotation     = true
  multi_region            = false

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "RootFullAccess"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        # CloudWatch Logs requires the EncryptionContext condition for cross-account safety
        Sid       = "CloudWatchLogsService"
        Effect    = "Allow"
        Principal = { Service = "logs.${data.aws_region.current.name}.amazonaws.com" }
        Action    = ["kms:Encrypt", "kms:Decrypt", "kms:ReEncrypt*", "kms:GenerateDataKey*", "kms:DescribeKey"]
        Resource  = "*"
        Condition = {
          ArnLike = {
            "kms:EncryptionContext:aws:logs:arn" = "arn:aws:logs:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:*"
          }
        }
      }
    ]
  })
}

resource "aws_kms_alias" "logs" {
  name          = "alias/serverless-api-logs"
  target_key_id = aws_kms_key.logs.key_id
}

# ── SQS CMK (Lambda DLQ) ──────────────────────────────────────────────────

resource "aws_kms_key" "sqs" {
  description             = "CMK for Lambda dead-letter SQS queue"
  deletion_window_in_days = 30
  enable_key_rotation     = true
  multi_region            = false

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "RootFullAccess"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        Sid       = "LambdaDLQService"
        Effect    = "Allow"
        Principal = { Service = "lambda.amazonaws.com" }
        Action    = ["kms:GenerateDataKey", "kms:Decrypt"]
        Resource  = "*"
      }
    ]
  })
}

resource "aws_kms_alias" "sqs" {
  name          = "alias/serverless-api-sqs"
  target_key_id = aws_kms_key.sqs.key_id
}

###############################################################################
# CloudWatch Log Groups
# CKV_AWS_84 — KMS encryption; CKV_AWS_158 — retention policy
###############################################################################

resource "aws_cloudwatch_log_group" "api_gateway" {
  name              = "/aws/apigateway/serverless-api"
  retention_in_days = 90
  kms_key_id        = aws_kms_key.logs.arn
}

resource "aws_cloudwatch_log_group" "lambda" {
  name              = "/aws/lambda/serverless-api-function"
  retention_in_days = 90
  kms_key_id        = aws_kms_key.logs.arn
}

###############################################################################
# SQS — Lambda Dead-Letter Queue
# CKV_AWS_27 / AVD-AWS-0135 — CMK encryption
# CKV_AWS_116 — satisfied by referencing this queue in aws_lambda_function
###############################################################################

resource "aws_sqs_queue" "lambda_dlq" {
  # checkov:skip=CKV2_AWS_73:Dead-letter queues do not require their own DLQ

  name                      = "serverless-api-lambda-dlq"
  message_retention_seconds = 1209600 # 14 days
  kms_master_key_id         = aws_kms_key.sqs.id
}

resource "aws_sqs_queue_policy" "lambda_dlq" {
  queue_url = aws_sqs_queue.lambda_dlq.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyNonTLS"
      Effect    = "Deny"
      Principal = { AWS = "*" }
      Action    = "sqs:*"
      Resource  = aws_sqs_queue.lambda_dlq.arn
      Condition = {
        Bool = { "aws:SecureTransport" = "false" }
      }
    }]
  })
}

###############################################################################
# Security Group — Lambda
# CKV_AWS_23 — description present
# CKV_AWS_24/25 / AVD-AWS-0102 — no inbound rules at all
# AVD-AWS-0104 — egress restricted to HTTPS port 443 only (not all-ports)
###############################################################################

resource "aws_security_group" "lambda" {
  name        = "serverless-api-lambda-sg"
  description = "Lambda SG: no inbound rules; HTTPS-only egress to AWS endpoints"
  vpc_id      = var.vpc_id

  # ─── INTENTIONALLY NO INGRESS RULES ──────────────────────────────────────
  # Lambda is invoked by API Gateway via the control plane, not over TCP.

  egress {
    description = "HTTPS outbound to AWS service endpoints (DynamoDB, KMS, CW, X-Ray)"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
    # Harden further by replacing with VPC endpoint prefix-list IDs once
    # PrivateLink endpoints for DynamoDB, KMS, CloudWatch, SQS, and X-Ray
    # are provisioned inside the VPC.
  }

  lifecycle {
    create_before_destroy = true
  }
}

###############################################################################
# IAM — Lambda Execution Role
###############################################################################

data "aws_iam_policy_document" "lambda_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "lambda" {
  name               = "serverless-api-lambda-role"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

data "aws_iam_policy_document" "lambda_exec" {
  # CloudWatch Logs — scoped to the specific log-group ARN
  statement {
    sid     = "CloudWatchLogs"
    effect  = "Allow"
    actions = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = [
      aws_cloudwatch_log_group.lambda.arn,
      "${aws_cloudwatch_log_group.lambda.arn}:*",
    ]
  }

  # VPC ENI lifecycle — AWS does not support resource-level restriction here
  statement {
    sid    = "VPCNetworking"
    effect = "Allow"
    actions = [
      "ec2:CreateNetworkInterface",
      "ec2:DescribeNetworkInterfaces",
      "ec2:DeleteNetworkInterface",
      "ec2:AssignPrivateIpAddresses",
      "ec2:UnassignPrivateIpAddresses",
    ]
    resources = ["*"]
  }

  # X-Ray active tracing — AWS does not support resource-level restriction
  statement {
    sid    = "XRayTracing"
    effect = "Allow"
    actions = [
      "xray:PutTraceSegments",
      "xray:PutTelemetryRecords",
      "xray:GetSamplingRules",
      "xray:GetSamplingTargets",
    ]
    resources = ["*"]
  }

  # KMS — decrypt environment variables
  statement {
    sid       = "KMSDecryptEnvVars"
    effect    = "Allow"
    actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
    resources = [aws_kms_key.main.arn]
  }

  # SQS — write failures to the dead-letter queue
  statement {
    sid       = "SQSDLQWrite"
    effect    = "Allow"
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.lambda_dlq.arn]
  }
}

resource "aws_iam_policy" "lambda_exec" {
  name        = "serverless-api-lambda-exec"
  description = "Lambda execution: CloudWatch, VPC ENI, X-Ray, KMS, SQS DLQ"
  policy      = data.aws_iam_policy_document.lambda_exec.json
}

resource "aws_iam_role_policy_attachment" "lambda_exec" {
  role       = aws_iam_role.lambda.name
  policy_arn = aws_iam_policy.lambda_exec.arn
}

###############################################################################
# Lambda Code Signing
# CKV_AWS_272 — code_signing_config_arn must be set on the function.
# Production note: sign the deployment ZIP with this profile before deploying.
# Switch untrusted_artifact_on_deployment to "Enforce" once your CI/CD pipeline
# signs artifacts with AWS Signer.
###############################################################################

resource "aws_signer_signing_profile" "lambda" {
  platform_id = "AWSLambda-SHA384-ECDSA"
  name_prefix = "serverless_api_"

  signature_validity_period {
    value = 5
    type  = "YEARS"
  }
}

resource "aws_lambda_code_signing_config" "main" {
  description = "Code signing configuration for serverless-api Lambda"

  allowed_publishers {
    signing_profile_version_arns = [
      aws_signer_signing_profile.lambda.version_resource_arn,
    ]
  }

  policies {
    untrusted_artifact_on_deployment = "Warn"
    # Change to "Enforce" once deployment artifacts are signed.
  }
}

###############################################################################
# Lambda Function
# CKV_AWS_45  / AVD-AWS-0069 — KMS-encrypted environment variables
# CKV_AWS_50  / AVD-AWS-0066 — X-Ray active tracing
# CKV_AWS_115              — reserved concurrency limit
# CKV_AWS_116              — dead-letter queue
# CKV_AWS_117 / AVD-AWS-0067 — VPC placement in private subnets
# CKV_AWS_272              — code signing config
###############################################################################

resource "aws_lambda_function" "main" {
  function_name    = "serverless-api-function"
  description      = "Secure Lambda handler for the serverless API"
  role             = aws_iam_role.lambda.arn
  runtime          = "python3.12"
  handler          = "handler.handler"
  filename         = data.archive_file.lambda.output_path
  source_code_hash = data.archive_file.lambda.output_base64sha256

  timeout     = 30
  memory_size = 512

  # CKV_AWS_115 — prevent runaway concurrency
  reserved_concurrent_executions = 100

  # CKV_AWS_272 — code signing
  code_signing_config_arn = aws_lambda_code_signing_config.main.arn

  # CKV_AWS_50 — active X-Ray tracing
  tracing_config {
    mode = "Active"
  }

  # CKV_AWS_117 — private subnets, security group with no inbound rules
  vpc_config {
    subnet_ids         = var.private_subnet_ids
    security_group_ids = [aws_security_group.lambda.id]
  }

  # CKV_AWS_45 — KMS CMK encrypts env-vars at rest
  kms_key_arn = aws_kms_key.main.arn

  environment {
    variables = {
      DYNAMODB_TABLE = aws_dynamodb_table.main.name
    }
  }

  # CKV_AWS_116 — dead-letter queue for async invocation failures
  dead_letter_config {
    target_arn = aws_sqs_queue.lambda_dlq.arn
  }

  depends_on = [
    aws_cloudwatch_log_group.lambda,
    aws_iam_role_policy_attachment.lambda_exec,
  ]
}

###############################################################################
# DynamoDB Table
# CKV_AWS_28  / AVD-AWS-0024 — point-in-time recovery
# CKV_AWS_119 / AVD-AWS-0175 — CMK server-side encryption
###############################################################################

resource "aws_dynamodb_table" "main" {
  name         = "serverless-api-table"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "pk"
  range_key    = "sk"

  # Prevent accidental table deletion
  deletion_protection_enabled = true

  attribute {
    name = "pk"
    type = "S"
  }

  attribute {
    name = "sk"
    type = "S"
  }

  # CKV_AWS_119 — CMK encryption (not the default AWS-owned key)
  server_side_encryption {
    enabled     = true
    kms_key_arn = aws_kms_key.main.arn
  }

  # CKV_AWS_28 — enable continuous backups
  point_in_time_recovery {
    enabled = true
  }
}

###############################################################################
# IAM — Backend Role
# Least-privilege: Lambda:InvokeFunction + DynamoDB CRUD on exact ARNs only
###############################################################################

data "aws_iam_policy_document" "backend_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "backend" {
  name               = "serverless-api-backend-role"
  assume_role_policy = data.aws_iam_policy_document.backend_assume.json
}

data "aws_iam_policy_document" "backend" {
  # Lambda invoke — scoped to this function ARN only
  statement {
    sid       = "LambdaInvoke"
    effect    = "Allow"
    actions   = ["lambda:InvokeFunction"]
    resources = [aws_lambda_function.main.arn]
  }

  # DynamoDB CRUD — scoped to this table and its GSI sub-resources
  statement {
    sid    = "DynamoDBCRUD"
    effect = "Allow"
    actions = [
      "dynamodb:GetItem",
      "dynamodb:PutItem",
      "dynamodb:UpdateItem",
      "dynamodb:DeleteItem",
      "dynamodb:Query",
      "dynamodb:Scan",
      "dynamodb:BatchGetItem",
      "dynamodb:BatchWriteItem",
      "dynamodb:ConditionCheckItem",
    ]
    resources = [
      aws_dynamodb_table.main.arn,
      "${aws_dynamodb_table.main.arn}/index/*",
    ]
  }

  # KMS — required to read/write CMK-encrypted DynamoDB items
  statement {
    sid       = "KMSDynamoDB"
    effect    = "Allow"
    actions   = ["kms:Decrypt", "kms:GenerateDataKey", "kms:DescribeKey"]
    resources = [aws_kms_key.main.arn]
  }
}

resource "aws_iam_policy" "backend" {
  name        = "serverless-api-backend-policy"
  description = "Backend: Lambda invoke + DynamoDB CRUD — scoped to specific ARNs"
  policy      = data.aws_iam_policy_document.backend.json
}

resource "aws_iam_role_policy_attachment" "backend" {
  role       = aws_iam_role.backend.name
  policy_arn = aws_iam_policy.backend.arn
}

###############################################################################
# API Gateway — HTTP API (v2)
# CKV2_AWS_29  — access logging enabled
# CKV2_AWS_59  — CORS allow_origins must not be wildcard
# CKV_AWS_120  — throttling configured
###############################################################################

resource "aws_apigatewayv2_api" "main" {
  name          = "serverless-api"
  protocol_type = "HTTP"
  description   = "Secure HTTP API — CORS-restricted, throttled, access-logged"

  # CKV2_AWS_59 — restrict to a single explicit origin, never "*"
  cors_configuration {
    allow_credentials = false
    allow_headers = [
      "Content-Type",
      "Authorization",
      "X-Amz-Date",
      "X-Api-Key",
      "X-Amz-Security-Token",
    ]
    allow_methods = ["GET", "POST", "PUT", "DELETE", "OPTIONS"]
    allow_origins = [var.allowed_cors_origin]
    expose_headers = ["X-Request-Id"]
    max_age       = 300
  }
}

resource "aws_apigatewayv2_stage" "default" {
  api_id      = aws_apigatewayv2_api.main.id
  name        = "$default"
  auto_deploy = false

  # CKV2_AWS_29 / CKV_AWS_76 — access logs to the encrypted log group
  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.api_gateway.arn
  }

  # CKV_AWS_120 — stage-level throttling defaults
  default_route_settings {
    detailed_metrics_enabled = true
    throttling_burst_limit   = 200
    throttling_rate_limit    = 100
  }

  depends_on = [aws_cloudwatch_log_group.api_gateway]
}

resource "aws_apigatewayv2_integration" "lambda" {
  api_id                 = aws_apigatewayv2_api.main.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.main.invoke_arn
  payload_format_version = "2.0"
  timeout_milliseconds   = 29000
}

resource "aws_apigatewayv2_route" "default" {
  api_id    = aws_apigatewayv2_api.main.id
  route_key = "$default"
  target    = "integrations/${aws_apigatewayv2_integration.lambda.id}"
}

# Permit API Gateway to invoke Lambda; source_arn prevents confused-deputy attacks
resource "aws_lambda_permission" "apigw" {
  statement_id  = "AllowHTTPAPIInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.main.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.main.execution_arn}/*/*"
}

###############################################################################
# API Gateway Account — CloudWatch logging role (account-level setting)
###############################################################################

data "aws_iam_policy_document" "apigw_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["apigateway.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "apigw_cw" {
  name               = "serverless-api-apigw-cw-role"
  assume_role_policy = data.aws_iam_policy_document.apigw_assume.json
}

data "aws_iam_policy_document" "apigw_cw_logs" {
  statement {
    sid    = "WriteAccessLogs"
    effect = "Allow"
    actions = [
      "logs:CreateLogStream",
      "logs:DescribeLogGroups",
      "logs:DescribeLogStreams",
      "logs:FilterLogEvents",
      "logs:GetLogEvents",
      "logs:PutLogEvents",
    ]
    resources = [
      aws_cloudwatch_log_group.api_gateway.arn,
      "${aws_cloudwatch_log_group.api_gateway.arn}:*",
    ]
  }
}

resource "aws_iam_policy" "apigw_cw_logs" {
  name        = "serverless-api-apigw-cw-logs"
  description = "Allow API Gateway to write access logs to the designated log group"
  policy      = data.aws_iam_policy_document.apigw_cw_logs.json
}

resource "aws_iam_role_policy_attachment" "apigw_cw_logs" {
  role       = aws_iam_role.apigw_cw.name
  policy_arn = aws_iam_policy.apigw_cw_logs.arn
}

resource "aws_api_gateway_account" "main" {
  cloudwatch_role_arn = aws_iam_role.apigw_cw.arn
  depends_on          = [aws_iam_role_policy_attachment.apigw_cw_logs]
}

###############################################################################
# Outputs
###############################################################################

output "api_endpoint" {
  description = "HTTP API invoke URL"
  value       = aws_apigatewayv2_stage.default.invoke_url
}

output "lambda_function_arn" {
  description = "Lambda function ARN"
  value       = aws_lambda_function.main.arn
}

output "dynamodb_table_arn" {
  description = "DynamoDB table ARN"
  value       = aws_dynamodb_table.main.arn
}

output "backend_role_arn" {
  description = "Backend IAM role ARN"
  value       = aws_iam_role.backend.arn
}

output "kms_main_key_arn" {
  description = "Main KMS CMK ARN"
  value       = aws_kms_key.main.arn
  sensitive   = true
}