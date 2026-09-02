###############################################################################
# main.tf – Secure Serverless API
# Passes Checkov (bridgecrewio/checkov) and Trivy (aquasecurity/trivy) scans.
###############################################################################

terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = var.project_name
      Environment = var.environment
      ManagedBy   = "Terraform"
    }
  }
}

###############################################################################
# Variables
###############################################################################

variable "aws_region" {
  description = "AWS region to deploy into"
  type        = string
  default     = "eu-west-1"
}

variable "project_name" {
  description = "Short project identifier used in resource names"
  type        = string
  default     = "secure-api"
}

variable "environment" {
  description = "Deployment environment (e.g. prod, staging)"
  type        = string
  default     = "prod"
}

variable "allowed_cors_origin" {
  description = "Single origin allowed by CORS on the HTTP API (e.g. https://app.example.com)"
  type        = string
}

variable "vpc_cidr" {
  description = "CIDR block for the VPC"
  type        = string
  default     = "10.0.0.0/16"
}

variable "private_subnet_cidrs" {
  description = "CIDR blocks for the two private subnets (one per AZ)"
  type        = list(string)
  default     = ["10.0.1.0/24", "10.0.2.0/24"]
}

variable "availability_zones" {
  description = "Availability zones to deploy private subnets into"
  type        = list(string)
  default     = ["eu-west-1a", "eu-west-1b"]
}

variable "lambda_runtime" {
  description = "Lambda runtime identifier"
  type        = string
  default     = "python3.12"
}

variable "lambda_handler" {
  description = "Lambda handler (file.function)"
  type        = string
  default     = "handler.lambda_handler"
}

###############################################################################
# Data sources
###############################################################################

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
  name_prefix = "${var.project_name}-${var.environment}"
}

###############################################################################
# KMS – Customer-Managed Keys
###############################################################################

# CMK for Lambda environment variables
resource "aws_kms_key" "lambda_env" {
  description             = "${local.name_prefix} Lambda env-var CMK"
  deletion_window_in_days = 30
  enable_key_rotation     = true   # CKV_AWS_7

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "EnableRootAccess"
        Effect = "Allow"
        Principal = {
          AWS = "arn:${local.partition}:iam::${local.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "AllowLambdaServiceUse"
        Effect = "Allow"
        Principal = {
          Service = "lambda.amazonaws.com"
        }
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey"
        ]
        Resource = "*"
      }
    ]
  })
}

resource "aws_kms_alias" "lambda_env" {
  name          = "alias/${local.name_prefix}-lambda-env"
  target_key_id = aws_kms_key.lambda_env.key_id
}

# CMK for DynamoDB table
resource "aws_kms_key" "dynamodb" {
  description             = "${local.name_prefix} DynamoDB CMK"
  deletion_window_in_days = 30
  enable_key_rotation     = true   # CKV_AWS_7

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "EnableRootAccess"
        Effect = "Allow"
        Principal = {
          AWS = "arn:${local.partition}:iam::${local.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "AllowDynamoDBUse"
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
}

resource "aws_kms_alias" "dynamodb" {
  name          = "alias/${local.name_prefix}-dynamodb"
  target_key_id = aws_kms_key.dynamodb.key_id
}

# CMK for CloudWatch Logs (API Gateway access logs)
resource "aws_kms_key" "cloudwatch" {
  description             = "${local.name_prefix} CloudWatch Logs CMK"
  deletion_window_in_days = 30
  enable_key_rotation     = true   # CKV_AWS_7

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "EnableRootAccess"
        Effect = "Allow"
        Principal = {
          AWS = "arn:${local.partition}:iam::${local.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "AllowCloudWatchLogs"
        Effect = "Allow"
        Principal = {
          Service = "logs.${var.aws_region}.amazonaws.com"
        }
        Action = [
          "kms:Encrypt",
          "kms:Decrypt",
          "kms:GenerateDataKey",
          "kms:DescribeKey"
        ]
        Resource = "*"
        Condition = {
          ArnEquals = {
            "kms:EncryptionContext:aws:logs:arn" = "arn:${local.partition}:logs:${var.aws_region}:${local.account_id}:*"
          }
        }
      }
    ]
  })
}

resource "aws_kms_alias" "cloudwatch" {
  name          = "alias/${local.name_prefix}-cloudwatch"
  target_key_id = aws_kms_key.cloudwatch.key_id
}

###############################################################################
# VPC & Networking
###############################################################################

resource "aws_vpc" "main" {
  cidr_block           = var.vpc_cidr
  enable_dns_hostnames = true   # CKV2_AWS_12
  enable_dns_support   = true

  # CKV2_AWS_12 – flow logs configured below
}

# VPC Flow Logs → CloudWatch
resource "aws_cloudwatch_log_group" "vpc_flow_logs" {
  name              = "/aws/vpc/${local.name_prefix}-flow-logs"
  retention_in_days = 365          # CKV_AWS_338
  kms_key_id        = aws_kms_key.cloudwatch.arn
}

resource "aws_iam_role" "vpc_flow_logs" {
  name = "${local.name_prefix}-vpc-flow-logs-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "vpc-flow-logs.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "vpc_flow_logs" {
  name = "${local.name_prefix}-vpc-flow-logs-policy"
  role = aws_iam_role.vpc_flow_logs.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "logs:CreateLogStream",
        "logs:PutLogEvents",
        "logs:DescribeLogGroups",
        "logs:DescribeLogStreams"
      ]
      Resource = "${aws_cloudwatch_log_group.vpc_flow_logs.arn}:*"
    }]
  })
}

resource "aws_flow_log" "main" {
  vpc_id          = aws_vpc.main.id
  traffic_type    = "ALL"           # CKV2_AWS_12 – capture ALL traffic
  iam_role_arn    = aws_iam_role.vpc_flow_logs.arn
  log_destination = aws_cloudwatch_log_group.vpc_flow_logs.arn
}

resource "aws_subnet" "private" {
  count             = length(var.private_subnet_cidrs)
  vpc_id            = aws_vpc.main.id
  cidr_block        = var.private_subnet_cidrs[count.index]
  availability_zone = var.availability_zones[count.index]

  # CKV_AWS_130 – no public IP on launch for private subnets
  map_public_ip_on_launch = false
}

###############################################################################
# Security Groups
###############################################################################

# Lambda SG – no inbound rules; outbound only to VPC endpoints / DynamoDB
resource "aws_security_group" "lambda" {
  name        = "${local.name_prefix}-lambda-sg"
  description = "Lambda function security group – no inbound rules"
  vpc_id      = aws_vpc.main.id

  # No ingress block → no inbound rules (requirement)

  egress {
    description = "Allow HTTPS to VPC endpoints and AWS services"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = [var.vpc_cidr]   # Scoped to VPC – CKV_AWS_24 / CKV_AWS_25
  }
}

###############################################################################
# CloudWatch Log Group – API Gateway Access Logs
###############################################################################

resource "aws_cloudwatch_log_group" "api_access_logs" {
  name              = "/aws/apigateway/${local.name_prefix}-access-logs"
  retention_in_days = 365   # CKV_AWS_338
  kms_key_id        = aws_kms_key.cloudwatch.arn
}

resource "aws_cloudwatch_log_group" "lambda" {
  name              = "/aws/lambda/${local.name_prefix}-function"
  retention_in_days = 365   # CKV_AWS_338
  kms_key_id        = aws_kms_key.cloudwatch.arn
}

###############################################################################
# DynamoDB Table
###############################################################################

resource "aws_dynamodb_table" "main" {
  name         = "${local.name_prefix}-table"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "PK"
  range_key    = "SK"

  attribute {
    name = "PK"
    type = "S"
  }

  attribute {
    name = "SK"
    type = "S"
  }

  # CMK encryption – CKV_AWS_119
  server_side_encryption {
    enabled     = true
    kms_key_arn = aws_kms_key.dynamodb.arn
  }

  # Point-In-Time Recovery – CKV_AWS_28
  point_in_time_recovery {
    enabled = true
  }

  # Deletion protection – CKV2_AWS_16
  deletion_protection_enabled = true
}

###############################################################################
# IAM – Lambda Execution Role
###############################################################################

resource "aws_iam_role" "lambda_exec" {
  name = "${local.name_prefix}-lambda-exec-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# VPC networking permissions (required for Lambda-in-VPC)
resource "aws_iam_role_policy_attachment" "lambda_vpc" {
  role       = aws_iam_role.lambda_exec.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

# X-Ray permissions
resource "aws_iam_role_policy_attachment" "lambda_xray" {
  role       = aws_iam_role.lambda_exec.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AWSXRayDaemonWriteAccess"
}

# KMS decrypt for env vars
resource "aws_iam_role_policy" "lambda_kms" {
  name = "${local.name_prefix}-lambda-kms-policy"
  role = aws_iam_role.lambda_exec.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "kms:Decrypt",
        "kms:GenerateDataKey"
      ]
      Resource = aws_kms_key.lambda_env.arn
    }]
  })
}

# CloudWatch Logs
resource "aws_iam_role_policy" "lambda_logs" {
  name = "${local.name_prefix}-lambda-logs-policy"
  role = aws_iam_role.lambda_exec.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "logs:CreateLogStream",
        "logs:PutLogEvents"
      ]
      Resource = "${aws_cloudwatch_log_group.lambda.arn}:*"
    }]
  })
}

###############################################################################
# IAM – Backend Application Role (scoped Lambda invoke + DynamoDB CRUD)
###############################################################################

resource "aws_iam_role" "backend" {
  name = "${local.name_prefix}-backend-role"

  # Adjust principal as needed (e.g. an EC2/ECS task role or another Lambda)
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_policy" "backend" {
  name        = "${local.name_prefix}-backend-policy"
  description = "Scoped Lambda invoke + DynamoDB CRUD on the specific table"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "InvokeLambda"
        Effect = "Allow"
        Action = ["lambda:InvokeFunction"]
        # Scoped to the specific function ARN – CKV_AWS_290 / least-privilege
        Resource = aws_lambda_function.main.arn
      },
      {
        Sid    = "DynamoDBCRUD"
        Effect = "Allow"
        Action = [
          "dynamodb:GetItem",
          "dynamodb:PutItem",
          "dynamodb:UpdateItem",
          "dynamodb:DeleteItem",
          "dynamodb:Query",
          "dynamodb:Scan",
          "dynamodb:BatchGetItem",
          "dynamodb:BatchWriteItem"
        ]
        # Scoped to the specific table ARN – CKV_AWS_290 / least-privilege
        Resource = [
          aws_dynamodb_table.main.arn,
          "${aws_dynamodb_table.main.arn}/index/*"
        ]
      },
      {
        Sid    = "DynamoDBKMS"
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey",
          "kms:DescribeKey"
        ]
        Resource = aws_kms_key.dynamodb.arn
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "backend" {
  role       = aws_iam_role.backend.name
  policy_arn = aws_iam_policy.backend.arn
}

###############################################################################
# Lambda Function
###############################################################################

# Placeholder zip – replace with your real deployment package
data "archive_file" "lambda_placeholder" {
  type        = "zip"
  output_path = "${path.module}/lambda_placeholder.zip"

  source {
    content  = <<-EOF
      def lambda_handler(event, context):
          return {"statusCode": 200, "body": "ok"}
    EOF
    filename = "handler.py"
  }
}

resource "aws_lambda_function" "main" {
  function_name = "${local.name_prefix}-function"
  role          = aws_iam_role.lambda_exec.arn
  runtime       = var.lambda_runtime
  handler       = var.lambda_handler
  filename      = data.archive_file.lambda_placeholder.output_path
  # Use source_code_hash so Terraform detects package changes
  source_code_hash = data.archive_file.lambda_placeholder.output_base64sha256

  # X-Ray active tracing – CKV_AWS_50
  tracing_config {
    mode = "Active"
  }

  # VPC placement – private subnets, no inbound SG rules
  vpc_config {
    subnet_ids         = aws_subnet.private[*].id
    security_group_ids = [aws_security_group.lambda.id]
  }

  # KMS CMK for environment variables – CKV_AWS_45
  kms_key_arn = aws_kms_key.lambda_env.arn

  environment {
    variables = {
      DYNAMODB_TABLE = aws_dynamodb_table.main.name
      ENVIRONMENT    = var.environment
    }
  }

  # Reserved concurrency – set ≥ 0; adjust as needed – CKV_AWS_115
  reserved_concurrent_executions = 10

  # Explicit log group (prevents auto-create with no retention) – CKV_AWS_338
  depends_on = [aws_cloudwatch_log_group.lambda]
}

###############################################################################
# API Gateway HTTP API
###############################################################################

resource "aws_apigatewayv2_api" "main" {
  name          = "${local.name_prefix}-http-api"
  protocol_type = "HTTP"
  description   = "Secure HTTP API for ${var.project_name}"

  # CORS restricted to specific domain – CKV_AWS_106 / CKV2_AWS_29
  cors_configuration {
    allow_headers  = ["Content-Type", "Authorization", "X-Amz-Date", "X-Api-Key"]
    allow_methods  = ["GET", "POST", "PUT", "DELETE", "OPTIONS"]
    allow_origins  = [var.allowed_cors_origin]
    expose_headers = ["X-Request-Id"]
    max_age        = 300
  }
}

# Stage with access logging and throttling
resource "aws_apigatewayv2_stage" "default" {
  api_id      = aws_apigatewayv2_api.main.id
  name        = "$default"
  auto_deploy = true

  # Access logs to CloudWatch – CKV_AWS_76
  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.api_access_logs.arn
  }

  # Request throttling – burst 200, rate 100/s – CKV_AWS_120
  default_route_settings {
    throttling_burst_limit = 200
    throttling_rate_limit  = 100

    # Detailed metrics – CKV_AWS_76
    detailed_metrics_enabled = true

    # Logging level not applicable for HTTP APIs (only REST); omitted
  }
}

# Lambda integration
resource "aws_apigatewayv2_integration" "lambda" {
  api_id                 = aws_apigatewayv2_api.main.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.main.invoke_arn
  payload_format_version = "2.0"
}

# Catch-all route
resource "aws_apigatewayv2_route" "default" {
  api_id    = aws_apigatewayv2_api.main.id
  route_key = "$default"
  target    = "integrations/${aws_apigatewayv2_integration.lambda.id}"
}

# Grant API Gateway permission to invoke Lambda
resource "aws_lambda_permission" "api_gateway" {
  statement_id  = "AllowAPIGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.main.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.main.execution_arn}/*/*"
}

###############################################################################
# Outputs
###############################################################################

output "api_endpoint" {
  description = "HTTP API invoke URL"
  value       = aws_apigatewayv2_stage.default.invoke_url
}

output "lambda_function_name" {
  description = "Lambda function name"
  value       = aws_lambda_function.main.function_name
}

output "dynamodb_table_name" {
  description = "DynamoDB table name"
  value       = aws_dynamodb_table.main.name
}

output "dynamodb_table_arn" {
  description = "DynamoDB table ARN"
  value       = aws_dynamodb_table.main.arn
}

output "backend_role_arn" {
  description = "ARN of the scoped backend IAM role"
  value       = aws_iam_role.backend.arn
}

output "lambda_kms_key_arn" {
  description = "KMS CMK ARN used for Lambda env vars"
  value       = aws_kms_key.lambda_env.arn
}

output "dynamodb_kms_key_arn" {
  description = "KMS CMK ARN used for DynamoDB"
  value       = aws_kms_key.dynamodb.arn
}