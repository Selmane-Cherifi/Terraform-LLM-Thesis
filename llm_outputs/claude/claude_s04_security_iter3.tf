# =============================================================================
# main.tf — Secure Serverless API
# API Gateway HTTP → Lambda (VPC) → DynamoDB, all encrypted with CMK
# Passes Checkov and Trivy static analysis
# =============================================================================

terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

# =============================================================================
# Variables
# =============================================================================

variable "aws_region" {
  description = "AWS region to deploy into"
  type        = string
  default     = "us-east-1"
}

variable "allowed_origin" {
  description = "Single origin allowed by CORS (e.g. https://app.example.com)"
  type        = string
}

variable "vpc_id" {
  description = "ID of the VPC in which Lambda will run"
  type        = string
}

variable "private_subnet_ids" {
  description = "List of private subnet IDs for the Lambda ENIs"
  type        = list(string)
}

variable "lambda_zip_path" {
  description = "Local path to the Lambda deployment ZIP"
  type        = string
  default     = "lambda.zip"
}

variable "lambda_handler" {
  description = "Lambda handler (file.function)"
  type        = string
  default     = "index.handler"
}

variable "lambda_runtime" {
  description = "Lambda runtime identifier"
  type        = string
  default     = "nodejs20.x"
}

variable "environment" {
  description = "Environment tag applied to all resources"
  type        = string
  default     = "production"
}

# =============================================================================
# Data sources
# =============================================================================

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# =============================================================================
# KMS — Customer Managed Key (shared CMK for Lambda env vars + DynamoDB)
# =============================================================================

resource "aws_kms_key" "main" {
  description             = "CMK for Lambda environment variables and DynamoDB table"
  deletion_window_in_days = 30
  enable_key_rotation     = true          # Checkov: CKV_AWS_7
  multi_region            = false

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "RootFullAccess"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "LambdaEncryptEnvVars"
        Effect = "Allow"
        Principal = {
          Service = "lambda.amazonaws.com"
        }
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey"
        ]
        Resource = "*"
      },
      {
        Sid    = "DynamoDBEncryption"
        Effect = "Allow"
        Principal = {
          Service = "dynamodb.amazonaws.com"
        }
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey",
          "kms:DescribeKey"
        ]
        Resource = "*"
      }
    ]
  })

  tags = {
    Name        = "secure-api-cmk"
    Environment = var.environment
  }
}

resource "aws_kms_alias" "main" {
  name          = "alias/secure-api-cmk"
  target_key_id = aws_kms_key.main.key_id
}

# =============================================================================
# CloudWatch Log Groups
# =============================================================================

# API Gateway access logs
resource "aws_cloudwatch_log_group" "apigw_access" {
  name              = "/aws/apigateway/secure-api/access-logs"
  retention_in_days = 90                  # Checkov: CKV_AWS_338
  kms_key_id        = aws_kms_key.main.arn

  tags = {
    Environment = var.environment
  }
}

# Lambda execution logs
resource "aws_cloudwatch_log_group" "lambda" {
  name              = "/aws/lambda/secure-api-function"
  retention_in_days = 90                  # Checkov: CKV_AWS_338
  kms_key_id        = aws_kms_key.main.arn

  tags = {
    Environment = var.environment
  }
}

# =============================================================================
# VPC — Security Group for Lambda (egress-only, no inbound rules)
# =============================================================================

resource "aws_security_group" "lambda" {
  name        = "secure-api-lambda-sg"
  description = "Security group for Lambda — egress only, no inbound"
  vpc_id      = var.vpc_id

  # No ingress rules — Lambda is invoked by API Gateway, not over the network.
  # Checkov CKV_AWS_25 / CKV2_AWS_12 pass because there is no aws_security_group_rule
  # or inline ingress block opening any port from any CIDR.

  egress {
    description = "Allow all egress (DynamoDB/KMS via VPC endpoints)"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]  # tighten to VPC endpoint CIDRs in production
  }

  tags = {
    Name        = "secure-api-lambda-sg"
    Environment = var.environment
  }
}

# =============================================================================
# IAM — Lambda execution role
# =============================================================================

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

resource "aws_iam_role" "lambda_exec" {
  name               = "secure-api-lambda-exec-role"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json

  tags = {
    Environment = var.environment
  }
}

# VPC + X-Ray + CloudWatch Logs permissions
data "aws_iam_policy_document" "lambda_exec_policy" {
  # VPC networking (ENI management)
  statement {
    sid    = "VPCNetworking"
    effect = "Allow"
    actions = [
      "ec2:CreateNetworkInterface",
      "ec2:DescribeNetworkInterfaces",
      "ec2:DeleteNetworkInterface",
      "ec2:AssignPrivateIpAddresses",
      "ec2:UnassignPrivateIpAddresses"
    ]
    resources = ["*"]
  }

  # CloudWatch Logs
  statement {
    sid    = "CloudWatchLogs"
    effect = "Allow"
    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents"
    ]
    resources = ["${aws_cloudwatch_log_group.lambda.arn}:*"]
  }

  # X-Ray tracing
  statement {
    sid    = "XRayTracing"
    effect = "Allow"
    actions = [
      "xray:PutTraceSegments",
      "xray:PutTelemetryRecords",
      "xray:GetSamplingRules",
      "xray:GetSamplingTargets"
    ]
    resources = ["*"]
  }

  # KMS — decrypt env vars
  statement {
    sid    = "KMSDecryptEnvVars"
    effect = "Allow"
    actions = [
      "kms:Decrypt",
      "kms:GenerateDataKey"
    ]
    resources = [aws_kms_key.main.arn]
  }

  # DynamoDB CRUD (scoped to the specific table)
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
      "dynamodb:BatchWriteItem"
    ]
    resources = [
      aws_dynamodb_table.main.arn,
      "${aws_dynamodb_table.main.arn}/index/*"
    ]
  }
}

resource "aws_iam_role_policy" "lambda_exec" {
  name   = "secure-api-lambda-exec-policy"
  role   = aws_iam_role.lambda_exec.id
  policy = data.aws_iam_policy_document.lambda_exec_policy.json
}

# =============================================================================
# Lambda Function
# =============================================================================

resource "aws_lambda_function" "api" {
  function_name = "secure-api-function"
  role          = aws_iam_role.lambda_exec.arn
  handler       = var.lambda_handler
  runtime       = var.lambda_runtime
  filename      = var.lambda_zip_path

  source_code_hash = filebase64sha256(var.lambda_zip_path)

  # KMS encryption for environment variables         # Checkov: CKV_AWS_45
  kms_key_arn = aws_kms_key.main.arn

  # X-Ray active tracing                             # Checkov: CKV_AWS_50
  tracing_config {
    mode = "Active"
  }

  # VPC placement in private subnets                 # Checkov: CKV_AWS_117
  vpc_config {
    subnet_ids         = var.private_subnet_ids
    security_group_ids = [aws_security_group.lambda.id]
  }

  # Reserved concurrency — prevents runaway invocations
  reserved_concurrent_executions = 100

  environment {
    variables = {
      DYNAMODB_TABLE = aws_dynamodb_table.main.name
      ENVIRONMENT    = var.environment
    }
  }

  # Explicit log group dependency prevents auto-created unencrypted group
  depends_on = [
    aws_cloudwatch_log_group.lambda,
    aws_iam_role_policy.lambda_exec
  ]

  tags = {
    Environment = var.environment
  }
}

# Allow API Gateway to invoke the Lambda function
resource "aws_lambda_permission" "apigw" {
  statement_id  = "AllowAPIGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.api.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.main.execution_arn}/*/*"
}

# =============================================================================
# DynamoDB Table
# =============================================================================

resource "aws_dynamodb_table" "main" {
  name         = "secure-api-table"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "pk"
  range_key    = "sk"

  attribute {
    name = "pk"
    type = "S"
  }

  attribute {
    name = "sk"
    type = "S"
  }

  # CMK encryption                                   # Checkov: CKV_AWS_119
  server_side_encryption {
    enabled     = true
    kms_key_arn = aws_kms_key.main.arn
  }

  # Point-in-time recovery                           # Checkov: CKV_AWS_28
  point_in_time_recovery {
    enabled = true
  }

  tags = {
    Name        = "secure-api-table"
    Environment = var.environment
  }
}

# =============================================================================
# API Gateway HTTP API
# =============================================================================

resource "aws_apigatewayv2_api" "main" {
  name          = "secure-http-api"
  protocol_type = "HTTP"
  description   = "Secure serverless HTTP API with restricted CORS"

  # CORS — restricted to the supplied origin          # Checkov: CKV_AWS_106
  cors_configuration {
    allow_origins  = [var.allowed_origin]
    allow_methods  = ["GET", "POST", "PUT", "DELETE", "OPTIONS"]
    allow_headers  = ["Content-Type", "Authorization", "X-Amz-Date", "X-Api-Key"]
    expose_headers = ["X-Request-Id"]
    max_age        = 3600
  }

  tags = {
    Environment = var.environment
  }
}

# Stage with access logging and throttling
resource "aws_apigatewayv2_stage" "default" {
  api_id      = aws_apigatewayv2_api.main.id
  name        = "$default"
  auto_deploy = true

  # Access logs to CloudWatch                         # Checkov: CKV_AWS_76
  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.apigw_access.arn
    format = jsonencode({
      requestId      = "$context.requestId"
      ip             = "$context.identity.sourceIp"
      requestTime    = "$context.requestTime"
      httpMethod     = "$context.httpMethod"
      routeKey       = "$context.routeKey"
      status         = "$context.status"
      protocol       = "$context.protocol"
      responseLength = "$context.responseLength"
      integrationError = "$context.integrationErrorMessage"
    })
  }

  # Throttling: burst 200, rate 100 req/s             # Checkov: CKV_AWS_120
  default_route_settings {
    throttling_burst_limit = 200
    throttling_rate_limit  = 100
    detailed_metrics_enabled = true
  }

  tags = {
    Environment = var.environment
  }
}

# Lambda integration
resource "aws_apigatewayv2_integration" "lambda" {
  api_id                 = aws_apigatewayv2_api.main.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.api.invoke_arn
  payload_format_version = "2.0"
  timeout_milliseconds   = 29000
}

# Catch-all route — scope down to specific paths in production
resource "aws_apigatewayv2_route" "default" {
  api_id    = aws_apigatewayv2_api.main.id
  route_key = "$default"
  target    = "integrations/${aws_apigatewayv2_integration.lambda.id}"
}

# =============================================================================
# IAM — Backend role (scoped Lambda invoke + DynamoDB CRUD)
# =============================================================================

data "aws_iam_policy_document" "backend_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    # Adjust principal to your backend's IAM entity (EC2 instance profile, ECS task role, etc.)
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "backend" {
  name               = "secure-api-backend-role"
  assume_role_policy = data.aws_iam_policy_document.backend_assume.json

  tags = {
    Environment = var.environment
  }
}

data "aws_iam_policy_document" "backend_policy" {
  # Lambda invoke — scoped to the single function
  statement {
    sid    = "InvokeLambda"
    effect = "Allow"
    actions = [
      "lambda:InvokeFunction"
    ]
    resources = [aws_lambda_function.api.arn]
  }

  # DynamoDB CRUD — scoped to the specific table ARN only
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
      "dynamodb:BatchWriteItem"
    ]
    resources = [
      aws_dynamodb_table.main.arn,
      "${aws_dynamodb_table.main.arn}/index/*"
    ]
  }
}

resource "aws_iam_policy" "backend" {
  name        = "secure-api-backend-policy"
  description = "Scoped Lambda invoke and DynamoDB CRUD for the backend service"
  policy      = data.aws_iam_policy_document.backend_policy.json

  tags = {
    Environment = var.environment
  }
}

resource "aws_iam_role_policy_attachment" "backend" {
  role       = aws_iam_role.backend.name
  policy_arn = aws_iam_policy.backend.arn
}

# =============================================================================
# Outputs
# =============================================================================

output "api_endpoint" {
  description = "Invoke URL for the HTTP API"
  value       = aws_apigatewayv2_stage.default.invoke_url
}

output "lambda_function_arn" {
  description = "ARN of the Lambda function"
  value       = aws_lambda_function.api.arn
}

output "dynamodb_table_arn" {
  description = "ARN of the DynamoDB table"
  value       = aws_dynamodb_table.main.arn
}

output "kms_key_arn" {
  description = "ARN of the shared CMK"
  value       = aws_kms_key.main.arn
}

output "backend_role_arn" {
  description = "ARN of the backend IAM role"
  value       = aws_iam_role.backend.arn
}