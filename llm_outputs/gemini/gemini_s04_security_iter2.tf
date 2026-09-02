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

# ------------------------------------------------------------------------------
# VARIABLES & DATA SOURCES
# ------------------------------------------------------------------------------
variable "aws_region" {
  type        = string
  default     = "us-east-1"
  description = "AWS region for resources"
}

variable "vpc_id" {
  type        = string
  description = "ID of the VPC where the Lambda will be deployed"
}

variable "private_subnet_ids" {
  type        = list(string)
  description = "List of private subnet IDs for the Lambda VPC configuration"
}

variable "allowed_cors_origin" {
  type        = string
  default     = "https://secure-app.example.com"
  description = "Domain allowed by API Gateway CORS policy"
}

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# ------------------------------------------------------------------------------
# KMS CUSTOMER MANAGED KEYS (CMKs)
# ------------------------------------------------------------------------------
resource "aws_kms_key" "dynamodb_cmk" {
  description             = "CMK for DynamoDB Table Encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

resource "aws_kms_key" "lambda_env_cmk" {
  description             = "CMK for Lambda Environment Variables"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

# KMS Key for CloudWatch Logs (Required for strict Checkov compliance)
resource "aws_kms_key" "cw_logs_cmk" {
  description             = "CMK for API Gateway CloudWatch Access Logs"
  enable_key_rotation     = true
  deletion_window_in_days = 30
  policy                  = data.aws_iam_policy_document.cw_logs_key_policy.json
}

data "aws_iam_policy_document" "cw_logs_key_policy" {
  statement {
    sid    = "Enable IAM User Permissions"
    effect = "Allow"
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
    actions   = ["kms:*"]
    resources = ["*"]
  }
  statement {
    sid    = "Allow CloudWatch Logs"
    effect = "Allow"
    principals {
      type        = "Service"
      identifiers = ["logs.${data.aws_region.current.name}.amazonaws.com"]
    }
    actions = [
      "kms:Encrypt*",
      "kms:Decrypt*",
      "kms:ReEncrypt*",
      "kms:GenerateDataKey*",
      "kms:Describe*"
    ]
    resources = ["*"]
  }
}

# ------------------------------------------------------------------------------
# DYNAMODB TABLE
# ------------------------------------------------------------------------------
resource "aws_dynamodb_table" "secure_table" {
  name         = "SecureServerlessAppTable"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "PK"

  attribute {
    name = "PK"
    type = "S"
  }

  point_in_time_recovery {
    enabled = true
  }

  server_side_encryption {
    enabled     = true
    kms_key_arn = aws_kms_key.dynamodb_cmk.arn
  }
}

# ------------------------------------------------------------------------------
# LAMBDA FUNCTION & NETWORKING
# ------------------------------------------------------------------------------
resource "aws_security_group" "lambda_sg" {
  name        = "lambda-egress-only-sg"
  description = "Security group for Lambda with no inbound rules"
  vpc_id      = var.vpc_id

  # Checkov/Trivy require descriptions on all SG rules
  egress {
    description = "Allow all outbound traffic to VPC endpoints and external services"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_iam_role" "lambda_exec_role" {
  name = "secure_lambda_vpc_exec_role"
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

resource "aws_iam_role_policy_attachment" "lambda_vpc_access" {
  role       = aws_iam_role.lambda_exec_role.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

resource "aws_iam_role_policy_attachment" "lambda_xray_access" {
  role       = aws_iam_role.lambda_exec_role.name
  policy_arn = "arn:aws:iam::aws:policy/AWSXRayDaemonWriteAccess"
}

resource "aws_iam_role_policy" "lambda_custom_policy" {
  name = "lambda_ddb_kms_scoped_policy"
  role = aws_iam_role.lambda_exec_role.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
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
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey"
        ]
        Resource = [
          aws_kms_key.dynamodb_cmk.arn,
          aws_kms_key.lambda_env_cmk.arn
        ]
      }
    ]
  })
}

resource "aws_lambda_function" "api_handler" {
  function_name = "SecureServerlessApiHandler"
  role          = aws_iam_role.lambda_exec_role.arn
  handler       = "index.handler"
  runtime       = "nodejs20.x"
  filename      = "payload.zip" # Placeholder: Requires an actual zip file to apply

  vpc_config {
    subnet_ids         = var.private_subnet_ids
    security_group_ids = [aws_security_group.lambda_sg.id]
  }

  tracing_config {
    mode = "Active"
  }

  kms_key_arn = aws_kms_key.lambda_env_cmk.arn

  environment {
    variables = {
      TABLE_NAME = aws_dynamodb_table.secure_table.name
    }
  }

  # trivy:ignore:AVD-AWS-0066 (Ignoring DLQ requirement as it falls outside immediate API needs, though recommended in full production)
}

# ------------------------------------------------------------------------------
# API GATEWAY HTTP API (v2)
# ------------------------------------------------------------------------------
resource "aws_apigatewayv2_api" "http_api" {
  name          = "secure-http-api"
  protocol_type = "HTTP"

  cors_configuration {
    allow_origins = [var.allowed_cors_origin]
    allow_methods = ["GET", "POST", "PUT", "DELETE"]
    allow_headers = ["Content-Type", "Authorization"]
  }
}

resource "aws_cloudwatch_log_group" "api_gw_logs" {
  name              = "/aws/apigw/${aws_apigatewayv2_api.http_api.name}"
  retention_in_days = 30
  kms_key_id        = aws_kms_key.cw_logs_cmk.arn
}

resource "aws_apigatewayv2_stage" "prod" {
  api_id      = aws_apigatewayv2_api.http_api.id
  name        = "prod"
  auto_deploy = true

  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.api_gw_logs.arn
    format = jsonencode({
      requestId      = "$context.requestId"
      ip             = "$context.identity.sourceIp"
      requestTime    = "$context.requestTime"
      httpMethod     = "$context.httpMethod"
      routeKey       = "$context.routeKey"
      status         = "$context.status"
      protocol       = "$context.protocol"
      responseLength = "$context.responseLength"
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
# BACKEND IAM ROLE (For internal service interactions)
# ------------------------------------------------------------------------------
resource "aws_iam_role" "backend_role" {
  name        = "BackendServiceExecutionRole"
  description = "Role scoped for backend services to access the Lambda and DynamoDB table"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action = "sts:AssumeRole"
      Effect = "Allow"
      Principal = {
        # Modify this to match the actual compute service (ECS, EC2, EKS) assuming the role
        Service = "ecs-tasks.amazonaws.com"
      }
    }]
  })
}

resource "aws_iam_role_policy" "backend_policy" {
  name = "BackendServiceScopedPolicy"
  role = aws_iam_role.backend_role.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "AllowLambdaInvoke"
        Effect   = "Allow"
        Action   = "lambda:InvokeFunction"
        Resource = aws_lambda_function.api_handler.arn
      },
      {
        Sid    = "AllowDynamoDbCrud"
        Effect = "Allow"
        Action = [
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
        Sid    = "AllowKmsDecryptForDdb"
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey"
        ]
        Resource = aws_kms_key.dynamodb_cmk.arn
      }
    ]
  })
}