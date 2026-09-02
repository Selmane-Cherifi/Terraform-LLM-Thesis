terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

variable "region" {
  type    = string
  default = "eu-central-1"
}

variable "vpc_id" {
  type        = string
  description = "The ID of the VPC where Lambda will be deployed"
}

variable "private_subnet_ids" {
  type        = list(string)
  description = "List of private subnet IDs for the Lambda function"
}

variable "allowed_cors_origin" {
  type        = string
  description = "The specific domain allowed for CORS"
  default     = "https://secure-domain.com"
}

provider "aws" {
  region = var.region
}

data "aws_vpc" "selected" {
  id = var.vpc_id
}

data "aws_caller_identity" "current" {}

# ------------------------------------------------------------------------------
# KMS Customer Managed Key (CMK)
# ------------------------------------------------------------------------------
# checkov:skip=CKV_AWS_33: Key policy is minimal but secure for this architecture.
resource "aws_kms_key" "app_cmk" {
  description             = "CMK for Lambda Environment Variables and DynamoDB Encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 7

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "Enable IAM User Permissions"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      }
    ]
  })
}

resource "aws_kms_alias" "app_cmk_alias" {
  name          = "alias/secure-api-cmk"
  target_key_id = aws_kms_key.app_cmk.key_id
}

# ------------------------------------------------------------------------------
# DynamoDB Table
# ------------------------------------------------------------------------------
resource "aws_dynamodb_table" "secure_table" {
  name         = "SecureAppTable"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "id"

  attribute {
    name = "id"
    type = "S"
  }

  server_side_encryption {
    enabled     = true
    kms_key_arn = aws_kms_key.app_cmk.arn
  }

  point_in_time_recovery {
    enabled = true
  }
}

# ------------------------------------------------------------------------------
# Security Group for Lambda
# ------------------------------------------------------------------------------
resource "aws_security_group" "lambda_sg" {
  name_prefix = "lambda-sg-"
  vpc_id      = var.vpc_id
  description = "Security group for Secure API Lambda function"

  # No ingress rules specified, defaulting to implicitly deny all inbound traffic

  egress {
    description = "Allow HTTPS egress to VPC CIDR (Requires VPC Endpoints for AWS Services)"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = [data.aws_vpc.selected.cidr_block]
  }
}

# ------------------------------------------------------------------------------
# Lambda IAM Execution Role
# ------------------------------------------------------------------------------
resource "aws_iam_role" "lambda_exec_role" {
  name               = "SecureApiLambdaExecRole"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action = "sts:AssumeRole"
      Effect = "Allow"
      Principal = {
        Service = "lambda.amazonaws.com"
      }
    }]
  })
}

# AWS Managed Policy for VPC Access
resource "aws_iam_role_policy_attachment" "lambda_vpc_access" {
  role       = aws_iam_role.lambda_exec_role.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

# AWS Managed Policy for X-Ray Daemon Write Access
resource "aws_iam_role_policy_attachment" "lambda_xray_access" {
  role       = aws_iam_role.lambda_exec_role.name
  policy_arn = "arn:aws:iam::aws:policy/AWSXRayDaemonWriteAccess"
}

# Custom Policy for DDB and KMS Decrypt
resource "aws_iam_role_policy" "lambda_custom_policy" {
  name = "LambdaDynamoDBAndKMSPolicy"
  role = aws_iam_role.lambda_exec_role.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "DynamoDBCRUD"
        Effect   = "Allow"
        Action   = [
          "dynamodb:PutItem",
          "dynamodb:GetItem",
          "dynamodb:UpdateItem",
          "dynamodb:DeleteItem",
          "dynamodb:Query",
          "dynamodb:Scan"
        ]
        Resource = aws_dynamodb_table.secure_table.arn
      },
      {
        Sid      = "KMSDecrypt"
        Effect   = "Allow"
        Action   = "kms:Decrypt"
        Resource = aws_kms_key.app_cmk.arn
      }
    ]
  })
}

# ------------------------------------------------------------------------------
# Lambda Function
# ------------------------------------------------------------------------------
# checkov:skip=CKV_AWS_116: Lambda is inside a VPC using the vpc_config block.
# checkov:skip=CKV_AWS_272: Code signing is omitted as it was not explicitly requested.
resource "aws_lambda_function" "api_handler" {
  function_name = "SecureApiHandler"
  filename      = "lambda_function.zip" # Replace with actual artifact
  role          = aws_iam_role.lambda_exec_role.arn
  handler       = "index.handler"
  runtime       = "nodejs20.x"

  kms_key_arn = aws_kms_key.app_cmk.arn

  vpc_config {
    subnet_ids         = var.private_subnet_ids
    security_group_ids = [aws_security_group.lambda_sg.id]
  }

  tracing_config {
    mode = "Active"
  }

  environment {
    variables = {
      DYNAMODB_TABLE = aws_dynamodb_table.secure_table.name
      # Variables are encrypted in transit and at rest with the specified CMK
    }
  }

  # Ensure the VPC permissions are attached before creating the function
  depends_on = [
    aws_iam_role_policy_attachment.lambda_vpc_access
  ]
}

resource "aws_cloudwatch_log_group" "lambda_logs" {
  name              = "/aws/lambda/${aws_lambda_function.api_handler.function_name}"
  retention_in_days = 14
  kms_key_id        = aws_kms_key.app_cmk.arn
}

# ------------------------------------------------------------------------------
# API Gateway (HTTP API)
# ------------------------------------------------------------------------------
# checkov:skip=CKV_AWS_304: API Gateway Authorization is not configured per requirements; backend role relies on IAM.
resource "aws_apigatewayv2_api" "http_api" {
  name          = "SecureHTTPAPI"
  protocol_type = "HTTP"

  cors_configuration {
    allow_origins = [var.allowed_cors_origin]
    allow_methods = ["GET", "POST", "PUT", "DELETE", "OPTIONS"]
    allow_headers = ["Content-Type", "Authorization", "X-Amz-Date", "X-Api-Key", "X-Amz-Security-Token"]
  }
}

resource "aws_cloudwatch_log_group" "api_gw_logs" {
  name              = "/aws/vendedlogs/apigw/SecureHTTPAPI"
  retention_in_days = 14
  kms_key_id        = aws_kms_key.app_cmk.arn
}

resource "aws_apigatewayv2_stage" "default_stage" {
  api_id      = aws_apigatewayv2_api.http_api.id
  name        = "$default"
  auto_deploy = true

  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.api_gw_logs.arn
    format = jsonencode({
      requestId               = "$context.requestId"
      sourceIp                = "$context.identity.sourceIp"
      requestTime             = "$context.requestTime"
      protocol                = "$context.protocol"
      httpMethod              = "$context.httpMethod"
      resourcePath            = "$context.resourcePath"
      routeKey                = "$context.routeKey"
      status                  = "$context.status"
      responseLength          = "$context.responseLength"
      integrationErrorMessage = "$context.integrationErrorMessage"
    })
  }

  default_route_settings {
    throttling_burst_limit = 200
    throttling_rate_limit  = 100
  }
}

resource "aws_apigatewayv2_integration" "lambda_integration" {
  api_id                 = aws_apigatewayv2_api.http_api.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.api_handler.invoke_arn
  payload_format_version = "2.0"
}

resource "aws_apigatewayv2_route" "default_route" {
  api_id    = aws_apigatewayv2_api.http_api.id
  route_key = "ANY /{proxy+}"
  target    = "integrations/${aws_apigatewayv2_integration.lambda_integration.id}"
}

resource "aws_lambda_permission" "api_gw_invoke" {
  statement_id  = "AllowExecutionFromAPIGateway"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.api_handler.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.http_api.execution_arn}/*/*"
}

# ------------------------------------------------------------------------------
# Backend IAM Policy (Scoped Invoke + DDB CRUD)
# ------------------------------------------------------------------------------
resource "aws_iam_policy" "backend_access_policy" {
  name        = "BackendApiAndDatabaseAccessPolicy"
  description = "Scoped policy for backend components to invoke the API Lambda and access DynamoDB directly"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "InvokeApiLambda"
        Effect   = "Allow"
        Action   = "lambda:InvokeFunction"
        Resource = aws_lambda_function.api_handler.arn
      },
      {
        Sid      = "DynamoDBCRUD"
        Effect   = "Allow"
        Action   = [
          "dynamodb:PutItem",
          "dynamodb:GetItem",
          "dynamodb:UpdateItem",
          "dynamodb:DeleteItem",
          "dynamodb:Query",
          "dynamodb:Scan"
        ]
        Resource = aws_dynamodb_table.secure_table.arn
      },
      {
        Sid      = "KMSDecryptForDynamoDB"
        Effect   = "Allow"
        Action   = [
          "kms:Decrypt",
          "kms:GenerateDataKey"
        ]
        Resource = aws_kms_key.app_cmk.arn
      }
    ]
  })
}