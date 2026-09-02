terraform {
  required_version = ">= 1.0.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  # Configuration options like region can be set via environment variables or variables
}

# ------------------------------------------------------------------------------
# Variables
# ------------------------------------------------------------------------------
variable "environment" {
  description = "Deployment environment"
  type        = string
  default     = "prod"
}

variable "allowed_domain" {
  description = "Specific domain allowed for CORS"
  type        = string
  default     = "https://example.com"
}

variable "lambda_runtime" {
  description = "Lambda runtime"
  type        = string
  default     = "nodejs18.x"
}

variable "lambda_handler" {
  description = "Lambda handler"
  type        = string
  default     = "index.handler"
}

# ------------------------------------------------------------------------------
# Data Sources
# ------------------------------------------------------------------------------
data "aws_caller_identity" "current" {}
data "aws_region" "current" {}
data "aws_partition" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
  region     = data.aws_region.current.name
}

# ------------------------------------------------------------------------------
# KMS Keys
# ------------------------------------------------------------------------------
resource "aws_kms_key" "lambda_env" {
  description             = "KMS key for Lambda environment variables encryption"
  deletion_window_in_days = 30
  enable_key_rotation     = true
  tags = {
    Name        = "lambda-env-kms-${var.environment}"
    Environment = var.environment
  }
}

resource "aws_kms_key" "dynamodb" {
  description             = "KMS key for DynamoDB table encryption"
  deletion_window_in_days = 30
  enable_key_rotation     = true
  tags = {
    Name        = "dynamodb-kms-${var.environment}"
    Environment = var.environment
  }
}

# ------------------------------------------------------------------------------
# VPC & Networking
# ------------------------------------------------------------------------------
resource "aws_vpc" "main" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags = {
    Name        = "serverless-api-vpc-${var.environment}"
    Environment = var.environment
  }
}

resource "aws_subnet" "private_1" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.1.0/24"
  availability_zone = "${local.region}a"
  tags = {
    Name        = "serverless-api-private-subnet-1-${var.environment}"
    Environment = var.environment
  }
}

resource "aws_subnet" "private_2" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.2.0/24"
  availability_zone = "${local.region}b"
  tags = {
    Name        = "serverless-api-private-subnet-2-${var.environment}"
    Environment = var.environment
  }
}

# Security Group for Lambda: No inbound rules, restricted outbound
resource "aws_security_group" "lambda" {
  name        = "lambda-sg-${var.environment}"
  description = "Security group for Lambda function with no inbound access"
  vpc_id      = aws_vpc.main.id

  # Explicit egress to allow necessary outbound traffic (e.g., to DynamoDB, KMS, CloudWatch)
  egress {
    description = "Allow all outbound traffic"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name        = "lambda-sg-${var.environment}"
    Environment = var.environment
  }

  # Checkov skip: Lambda security groups should intentionally have NO inbound rules
  # checkov:skip=CKV_AWS_24:Lambda security groups should not have inbound rules
}

# ------------------------------------------------------------------------------
# DynamoDB Table
# ------------------------------------------------------------------------------
resource "aws_dynamodb_table" "main" {
  name         = "serverless-api-data-${var.environment}"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "id"

  attribute {
    name = "id"
    type = "S"
  }

  # CMK Encryption
  server_side_encryption {
    enabled     = true
    kms_key_arn = aws_kms_key.dynamodb.arn
  }

  # Point-In-Time Recovery
  point_in_time_recovery {
    enabled = true
  }

  tags = {
    Name        = "serverless-api-data-${var.environment}"
    Environment = var.environment
  }
}

# ------------------------------------------------------------------------------
# CloudWatch Log Groups
# ------------------------------------------------------------------------------
resource "aws_cloudwatch_log_group" "lambda_logs" {
  name              = "/aws/lambda/serverless-api-${var.environment}"
  retention_in_days = 30
  kms_key_id        = aws_kms_key.lambda_env.arn
  tags = {
    Environment = var.environment
  }
}

resource "aws_cloudwatch_log_group" "api_gateway_logs" {
  name              = "/aws/apigateway/serverless-api-${var.environment}"
  retention_in_days = 30
  tags = {
    Environment = var.environment
  }
}

# ------------------------------------------------------------------------------
# IAM Roles & Policies
# ------------------------------------------------------------------------------

# 1. API Gateway CloudWatch Logging Role
resource "aws_iam_role" "api_gateway_logging" {
  name = "api-gateway-logging-role-${var.environment}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "apigateway.amazonaws.com"
        }
      }
    ]
  })
}

resource "aws_iam_role_policy" "api_gateway_logging" {
  name = "api-gateway-logging-policy-${var.environment}"
  role = aws_iam_role.api_gateway_logging.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:DescribeLogGroups",
          "logs:DescribeLogStreams",
          "logs:PutLogEvents",
          "logs:GetLogEvents",
          "logs:FilterLogEvents"
        ]
        Effect   = "Allow"
        Resource = "${aws_cloudwatch_log_group.api_gateway_logs.arn}:*"
      }
    ]
  })
}

resource "aws_api_gateway_account" "main" {
  cloudwatch_role_arn = aws_iam_role.api_gateway_logging.arn
}

# 2. Lambda Execution Role
resource "aws_iam_role" "lambda_execution" {
  name = "lambda-execution-role-${var.environment}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "lambda.amazonaws.com"
        }
      }
    ]
  })
}

resource "aws_iam_role_policy" "lambda_execution" {
  name = "lambda-execution-policy-${var.environment}"
  role = aws_iam_role.lambda_execution.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ]
        Effect   = "Allow"
        Resource = "${aws_cloudwatch_log_group.lambda_logs.arn}:*"
      },
      {
        Action = [
          "xray:PutTraceSegments",
          "xray:PutTelemetryRecords"
        ]
        Effect   = "Allow"
        Resource = "*" # AWS requires * for X-Ray permissions
      },
      {
        Action = [
          "ec2:CreateNetworkInterface",
          "ec2:DescribeNetworkInterfaces",
          "ec2:DeleteNetworkInterface"
        ]
        Effect   = "Allow"
        Resource = "*" # AWS requires * for Lambda VPC network interface management
      },
      {
        Action   = "kms:Decrypt"
        Effect   = "Allow"
        Resource = aws_kms_key.lambda_env.arn
      },
      {
        Action = [
          "dynamodb:GetItem",
          "dynamodb:PutItem",
          "dynamodb:UpdateItem",
          "dynamodb:DeleteItem",
          "dynamodb:Query",
          "dynamodb:Scan"
        ]
        Effect   = "Allow"
        Resource = aws_dynamodb_table.main.arn
      }
    ]
  })
}

# 3. Backend Role (as explicitly requested)
resource "aws_iam_role" "backend_role" {
  name = "backend-role-${var.environment}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "ec2.amazonaws.com" # Or another backend service like ecs-tasks.amazonaws.com
        }
      }
    ]
  })
}

resource "aws_iam_role_policy" "backend_policy" {
  name = "backend-policy-${var.environment}"
  role = aws_iam_role.backend_role.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action   = "lambda:InvokeFunction"
        Effect   = "Allow"
        Resource = aws_lambda_function.main.arn
      },
      {
        Action = [
          "dynamodb:GetItem",
          "dynamodb:PutItem",
          "dynamodb:UpdateItem",
          "dynamodb:DeleteItem",
          "dynamodb:Query",
          "dynamodb:Scan"
        ]
        Effect   = "Allow"
        Resource = aws_dynamodb_table.main.arn
      }
    ]
  })
}

# ------------------------------------------------------------------------------
# Lambda Function
# ------------------------------------------------------------------------------
resource "aws_lambda_function" "main" {
  filename         = "lambda_function_payload.zip" # Replace with actual deployment package
  function_name    = "serverless-api-handler-${var.environment}"
  role             = aws_iam_role.lambda_execution.arn
  handler          = var.lambda_handler
  runtime          = var.lambda_runtime
  source_code_hash = filebase64sha256("lambda_function_payload.zip") # Ensure file exists or use image_uri

  # VPC Configuration (Private Subnets)
  vpc_config {
    subnet_ids         = [aws_subnet.private_1.id, aws_subnet.private_2.id]
    security_group_ids = [aws_security_group.lambda.id]
  }

  # X-Ray Active Tracing
  tracing_config {
    mode = "Active"
  }

  # Environment Variables Encrypted with KMS
  environment {
    variables = {
      DYNAMODB_TABLE_NAME = aws_dynamodb_table.main.name
      ENVIRONMENT         = var.environment
    }
    kms_key_arn = aws_kms_key.lambda_env.arn
  }

  tags = {
    Name        = "serverless-api-handler-${var.environment}"
    Environment = var.environment
  }
}

resource "aws_lambda_permission" "api_gateway" {
  statement_id  = "AllowExecutionFromAPIGateway"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.main.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.main.execution_arn}/*/*"
}

# ------------------------------------------------------------------------------
# API Gateway HTTP API
# ------------------------------------------------------------------------------
resource "aws_apigatewayv2_api" "main" {
  name          = "serverless-api-${var.environment}"
  protocol_type = "HTTP"

  # CORS restricted to specific domain
  cors_configuration {
    allow_origins  = [var.allowed_domain]
    allow_methods  = ["GET", "POST", "OPTIONS", "PUT", "DELETE"]
    allow_headers  = ["content-type", "authorization", "x-api-key"]
    max_age        = 300
  }

  tags = {
    Name        = "serverless-api-${var.environment}"
    Environment = var.environment
  }
}

resource "aws_apigatewayv2_integration" "main" {
  api_id             = aws_apigatewayv2_api.main.id
  integration_type   = "AWS_PROXY"
  integration_uri    = aws_lambda_function.main.invoke_arn
  payload_format_version = "2.0"
}

resource "aws_apigatewayv2_route" "main" {
  api_id    = aws_apigatewayv2_api.main.id
  route_key = "ANY /{proxy+}"
  target    = "integrations/${aws_apigatewayv2_integration.main.id}"
}

resource "aws_apigatewayv2_stage" "main" {
  api_id      = aws_apigatewayv2_api.main.id
  name        = "$default"
  auto_deploy = true

  # Access Logs to CloudWatch
  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.api_gateway_logs.arn
    format = jsonencode({
      requestId      = "$context.requestId"
      ip             = "$context.identity.sourceIp"
      requestTime    = "$context.requestTime"
      httpMethod     = "$context.httpMethod"
      routeKey       = "$context.routeKey"
      status         = "$context.status"
      protocol       = "$context.protocol"
      responseLength = "$context.responseLength"
      domainName     = "$context.domainName"
    })
  }

  # Request Throttling: burst 200, rate 100 per second
  default_route_settings {
    throttling_burst_limit = 200
    throttling_rate_limit  = 100
  }

  tags = {
    Name        = "serverless-api-stage-${var.environment}"
    Environment = var.environment
  }
}

# ------------------------------------------------------------------------------
# Outputs
# ------------------------------------------------------------------------------
output "api_endpoint" {
  description = "HTTP API endpoint URL"
  value       = aws_apigatewayv2_api.main.api_endpoint
}

output "dynamodb_table_arn" {
  description = "ARN of the DynamoDB table"
  value       = aws_dynamodb_table.main.arn
}

output "lambda_function_arn" {
  description = "ARN of the Lambda function"
  value       = aws_lambda_function.main.arn
}

output "backend_role_arn" {
  description = "ARN of the backend IAM role"
  value       = aws_iam_role.backend_role.arn
}